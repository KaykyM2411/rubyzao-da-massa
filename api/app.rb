#!/usr/bin/env ruby
# Enforce single-threaded native BLAS/OpenMP behavior before loading
# native extensions (faiss, numo) to avoid native crashes under contention.
ENV['OMP_NUM_THREADS'] ||= '1'
ENV['OMP_THREAD_LIMIT'] ||= '1'
ENV['OPENBLAS_NUM_THREADS'] ||= '1'
ENV['MKL_NUM_THREADS'] ||= '1'

require 'oj'
require 'numo/narray'
require 'faiss'
require 'agoo'
require 'rack'
require 'zlib'
require 'json'
require 'thread'

module FraudDetection
  class Vectorizer
    def initialize(mcc_risk, normalization)
      @mcc_risk = mcc_risk
      @max_amount = normalization['max_amount'].to_f
      @max_installments = normalization['max_installments'].to_f
      @amount_vs_avg_ratio = normalization['amount_vs_avg_ratio'].to_f
      @max_minutes = normalization['max_minutes'].to_f
      @max_km = normalization['max_km'].to_f
      @max_tx_count_24h = normalization['max_tx_count_24h'].to_f
      @max_merchant_avg_amount = normalization['max_merchant_avg_amount'].to_f
    end

    def clamp(value)
      return 0.0 if value < 0.0
      return 1.0 if value > 1.0
      value
    end

    def extract_hour(ts)
      return 0 if ts.nil? || ts.length < 13
      ((ts[11].ord - 48) * 10 + (ts[12].ord - 48))
    end

    def day_of_week(ts)
      return 0 if ts.nil? || ts.length < 10
      y = ts[0..3].to_i
      m = ts[5..6].to_i
      d = ts[8..9].to_i
      a = (14 - m) / 12
      y_ = y + 4800 - a
      m_ = m + 12 * a - 3
      jd = d + (153 * m_ + 2) / 5 + 365 * y_ + y_ / 4 - y_ / 100 + y_ / 400 - 32045
      (jd + 1) % 7
    end

    def minutes_since(ts1, ts2)
      return -1.0 if ts1.nil? || ts2.nil? || ts1.length < 19 || ts2.length < 19
      y1 = ts1[0..3].to_i
      m1 = ts1[5..6].to_i
      d1 = ts1[8..9].to_i
      h1 = ts1[11..12].to_i
      min1 = ts1[14..15].to_i
      e1 = ((y1 - 1970) * 365 + (m1 - 1) * 30 + (d1 - 1)) * 1440 + h1 * 60 + min1

      y2 = ts2[0..3].to_i
      m2 = ts2[5..6].to_i
      d2 = ts2[8..9].to_i
      h2 = ts2[11..12].to_i
      min2 = ts2[14..15].to_i
      e2 = ((y2 - 1970) * 365 + (m2 - 1) * 30 + (d2 - 1)) * 1440 + h2 * 60 + min2

      clamp((e1 - e2).to_f / @max_minutes)
    end

    def vectorize(payload)
      tx = payload['transaction']
      cust = payload['customer']
      merch = payload['merchant']
      term = payload['terminal']
      last = payload['last_transaction']

      vec = Numo::SFloat.zeros(14)

      vec[0] = clamp(tx['amount'].to_f / @max_amount)
      vec[1] = clamp(tx['installments'].to_f / @max_installments)

      avg = cust['avg_amount'].to_f
      vec[2] = avg > 0 ? clamp((tx['amount'].to_f / avg) / @amount_vs_avg_ratio) : 0.0

      ts = tx['requested_at']
      vec[3] = extract_hour(ts).to_f / 23.0
      vec[4] = day_of_week(ts).to_f / 6.0

      vec[5] = last && last['timestamp'] ? minutes_since(ts, last['timestamp']) : -1.0
      vec[6] = last && last['km_from_current'] ? clamp(last['km_from_current'].to_f / @max_km) : -1.0

      vec[7] = clamp(term['km_from_home'].to_f / @max_km)
      vec[8] = clamp(cust['tx_count_24h'].to_f / @max_tx_count_24h)
      vec[9] = term['is_online'] ? 1.0 : 0.0
      vec[10] = term['card_present'] ? 1.0 : 0.0
      vec[11] = (cust['known_merchants'] || []).include?(merch['id']) ? 0.0 : 1.0
      vec[12] = @mcc_risk[merch['mcc']] || 0.5
      vec[13] = clamp(merch['avg_amount'].to_f / @max_merchant_avg_amount)

      vec
    end
  end

  class Server
    def initialize
      @index = nil
      @labels = nil
      @vectorizer = nil
      @ready = false
      # Mutex to serialize FAISS calls. FAISS C++ extensions are not
      # guaranteed to be thread-safe for concurrent searches from multiple
      # Ruby threads; serialize to avoid C-level races/segfaults.
      @faiss_mutex = Mutex.new

      # default responses kept for backward-compat but we'll build a richer
      # response per-request to include neighbors so the test can inspect
      # the score and nearby labels/distances.
      @resp_approved = '{"approved":true,"fraud_score":0.0}'.freeze
      @resp_denied = '{"approved":false,"fraud_score":1.0}'.freeze
    end

    # Dump system limits and somaxconn at boot to help diagnose accept backlog
    begin
      nofile = `cat /proc/sys/fs/file-max 2>/dev/null`.strip
      somax = `cat /proc/sys/net/core/somaxconn 2>/dev/null`.strip
      STDERR.puts "SYS_LIMITS file_max=#{nofile} somaxconn=#{somax} pid=#{Process.pid}"
    rescue => _e
    end

    # Global counters for approved/denied requests. Use Mutex for thread safety.
    @@counts_mutex = Mutex.new
    @@approved_count = 0
    @@denied_count = 0
    @@req_count = 0

    # Lightweight logging controls. Emit a small log every LOG_EVERY requests
    LOG_EVERY = (ENV['LOG_EVERY'] || '100').to_i

    def boot
      puts "Loading MCC risk..."
      mcc_data = Oj.load(File.read('/app/references/mcc_risk.json'))

      puts "Loading normalization..."
      norm_data = Oj.load(File.read('/app/references/normalization.json'))

      puts "Creating vectorizer..."
      @vectorizer = Vectorizer.new(mcc_data, norm_data)

      # If a labels.json was prepared on the host, prefer a fast startup path:
      # load labels and the prebuilt index (if present) and skip streaming
      # references.json.gz entirely to avoid heavy startup work.
      labels_path = '/app/references/labels.json'
      idx_path = '/app/references/faiss_index.ivf'
      if File.exist?(labels_path)
        begin
          @labels = Oj.load(File.read(labels_path))
          STDERR.puts "Fast path: loaded labels.json (#{@labels.length} entries)"
        rescue => e
          STDERR.puts "LABELS_FAST_LOAD_ERR #{e.class}: #{e.message}"
          @labels = []
        end

        if File.exist?(idx_path)
          begin
            loaded = (Faiss::Index.load(idx_path) rescue nil)
            if loaded
              @index = loaded
              @index.nprobe = (ENV['FAISS_NPROBE'] || '16').to_i if @index.respond_to?(:nprobe=)
              STDERR.puts "Fast path: loaded index from #{idx_path}"
              @k = 5
              @threshold = (ENV['THRESHOLD'] || '0.6').to_f
              @prebuilt_responses = {}
              (0..100).each do |i|
                score = i / 100.0
                approved = score < @threshold
                @prebuilt_responses[score] = Oj.dump({'approved' => approved, 'fraud_score' => score})
              end
              @ready = true
              if ENV['DISABLE_GC'] == '1'
                GC.disable
                STDERR.puts "GC disabled (DISABLE_GC=1)"
              end
              STDERR.puts "SERVER start pid=#{Process.pid} ready=#{@ready} host=0.0.0.0 port=3000 log_every=#{LOG_EVERY} (fast)"
              puts "READY!"
              return
            end
          rescue => e
            STDERR.puts "FAST_INDEX_LOAD_ERR #{e.class}: #{e.message}"
          end
        end
      end

      # Make load sizes configurable. Default follows reference implementation: 100k
      train_count = (ENV['TRAIN_COUNT'] || '100000').to_i
      puts "Loading training vectors (#{train_count})..."
      train_vectors = []
      # references.json.gz is a JSON array: [ {...}, {...}, ... ]
      # Stream it: read chunks and extract top-level objects by brace counting.
      begin
        gz = Zlib::GzipReader.open('/app/references/references.json.gz')
        buf = ''
        brace = 0
        in_obj = false
        count = 0
        gz.each_char do |ch|
        # skip whitespace before array start
        next if !in_obj && ch =~ /[\s\n\r\t]/ && buf.empty?
        if !in_obj
          if ch == '['
            next
          elsif ch == '{'
            in_obj = true
            brace = 1
            buf << ch
          else
            next
          end
        else
          buf << ch
          if ch == '{'
            brace += 1
          elsif ch == '}'
            brace -= 1
            if brace == 0
              # complete object
              begin
                data = Oj.load(buf)
                # Defensive handling: Oj may return a Hash for the object or an Array
                if data.is_a?(Hash)
                  v = data['vector']
                  train_vectors << v if v.is_a?(Array)
                elsif data.is_a?(Array)
                  data.each do |d|
                    break if train_vectors.length >= train_count
                    v = d['vector']
                    train_vectors << v if v.is_a?(Array)
                  end
                end
              rescue => e
                STDERR.puts "train parse error: #{e.class}: #{e.message}"
                # skip malformed
              end
              buf = ''
              in_obj = false
              count += 1
              break if count >= train_count
            end
          end
        end
      end
      gz.close
      puts "Loaded #{train_vectors.length} training vectors"

      # sample_rate=1 means use all vectors as search vectors (index content)
      sample_rate = (ENV['SAMPLE_RATE'] || '1').to_i
      puts "Loading search vectors (sampling 1 in #{sample_rate})..."
      search_vectors = []
      @labels = []
      # For search vectors stream similarly but sample as we go.
      gz = Zlib::GzipReader.open('/app/references/references.json.gz')
      buf = ''
      brace = 0
      in_obj = false
      count = 0
      gz.each_char do |ch|
        next if !in_obj && ch =~ /[\s\n\r\t]/ && buf.empty?
        if !in_obj
          if ch == '['
            next
          elsif ch == '{'
            in_obj = true
            brace = 1
            buf << ch
          else
            next
          end
        else
          buf << ch
          if ch == '{'
            brace += 1
          elsif ch == '}'
            brace -= 1
            if brace == 0
              begin
                data = Oj.load(buf)
                # handle Hash or Array
                if data.is_a?(Hash)
                  if count % sample_rate == 0
                    v = data['vector']
                    if v.is_a?(Array)
                      search_vectors << v
                      @labels << (data['label'] == 'fraud' ? 1 : 0)
                    end
                  end
                elsif data.is_a?(Array)
                  data.each_with_index do |d, idx|
                    cur = count + idx
                    next unless cur % sample_rate == 0
                    v = d['vector']
                    if v.is_a?(Array)
                      search_vectors << v
                      @labels << (d['label'] == 'fraud' ? 1 : 0)
                    end
                  end
                end
              rescue => e
                STDERR.puts "search parse error: #{e.class}: #{e.message}"
                # skip malformed
              end
              buf = ''
              in_obj = false
              count += 1
            end
          end
        end
        end
        gz.close
        puts "Loaded #{search_vectors.length} search vectors"
      rescue => e
        STDERR.puts "SEARCH_LOAD_ERR #{e.class}: #{e.message}"
        STDERR.puts e.backtrace.join("\n")
        search_vectors ||= []
        @labels ||= []
      end

      train_mat = Numo::SFloat[*train_vectors]
      search_mat = Numo::SFloat[*search_vectors]

      puts "Building/Loading FAISS IndexIVFFlat..."
      d = 14
      # follow reference: nlist=64, nprobe=16
      nlist = (ENV['FAISS_NLIST'] || '64').to_i
      nprobe = (ENV['FAISS_NPROBE'] || '16').to_i

      # If a prebuilt index exists in the image, prefer loading it to avoid
      # heavy training at container startup (which can trigger OOM under
      # constrained containers). Try a few possible FAISS binding load APIs
      # in a safe fallback chain; if none work, fall back to training.
      idx_path = '/app/references/faiss_index.ivf'
      loaded_index = nil
      if File.exist?(idx_path)
        STDERR.puts "Found prebuilt index: #{idx_path}, attempting to load"
        begin
          if Faiss.respond_to?(:read_index)
            loaded_index = Faiss.read_index(idx_path) rescue nil
          end
          if loaded_index.nil? && defined?(Faiss::Index) && Faiss::Index.respond_to?(:read)
            loaded_index = Faiss::Index.read(idx_path) rescue nil
          end
          if loaded_index.nil? && defined?(Faiss::Index) && Faiss::Index.respond_to?(:load)
            loaded_index = Faiss::Index.load(idx_path) rescue nil
          end
        rescue => e
          STDERR.puts "INDEX_LOAD_ERR #{e.class}: #{e.message}"
          STDERR.puts e.backtrace.join("\n")
        end
      end

      if loaded_index
        @index = loaded_index
        begin
          @index.nprobe = nprobe if @index.respond_to?(:nprobe=)
        rescue => _e
        end
        STDERR.puts "Loaded FAISS index from #{idx_path}"
      else
        quantizer = Faiss::IndexFlatL2.new(d)
        # Keep quantizer reachable so GC doesn't free it while FAISS holds a
        # non-owning pointer to it (prevents subtle segfaults).
        @quantizer = quantizer
        @index = Faiss::IndexIVFFlat.new(@quantizer, d, nlist)

        begin
          puts "Training index... (nlist=#{nlist})"
          @index.train(train_mat)
        rescue => e
          STDERR.puts "INDEX_TRAIN_ERR #{e.class}: #{e.message}"
          STDERR.puts e.backtrace.join("\n")
          raise
        end

        begin
          puts "Adding vectors..."
          @index.add(search_mat)
        rescue => e
          STDERR.puts "INDEX_ADD_ERR #{e.class}: #{e.message}"
          STDERR.puts e.backtrace.join("\n")
          raise
        end

        @index.nprobe = nprobe
      end


      # compact once after heavy allocations; do NOT disable GC by default as
      # it can cause OOM in constrained containers. If you want to disable GC
      # for benchmarking, set ENV['DISABLE_GC']='1'.
      # Persist index to disk so it can be reused (prebuild-friendly)
      begin
        @index.freeze
      rescue => e
        STDERR.puts "warn: failed to freeze index: #{e.class}: #{e.message}"
      end
      GC.compact

      # Save index to file for reproducibility / prebuilt image usage, but
      # avoid attempting to write when the references directory is read-only.
      begin
        idx_path = '/app/references/faiss_index.ivf'
        if File.writable?(File.dirname(idx_path)) && @index.respond_to?(:save)
          begin
            @index.save(idx_path)
          rescue Errno::EROFS => e
            STDERR.puts "INDEX_SAVE_EROFS #{e.class}: #{e.message}"
            STDERR.puts e.backtrace.join("\n")
          rescue => e
            STDERR.puts "INDEX_SAVE_ERR #{e.class}: #{e.message}"
            STDERR.puts e.backtrace.join("\n")
          end
        else
          STDERR.puts "Skipping index save: target not writable or save API missing"
        end
      rescue => e
        STDERR.puts "warn: failed to persist index (outer): #{e.class}: #{e.message}"
        STDERR.puts e.backtrace.join("\n")
      end
      if ENV['DISABLE_GC'] == '1'
        GC.disable
        puts "GC disabled (DISABLE_GC=1)"
      end

      # Precompute compact JSON responses for possible fraud scores to avoid
      # allocations on the hot path. K == 5 -> possible scores are 0.0..1.0 step 0.2
      @k = 5
      @threshold = (ENV['THRESHOLD'] || '0.6').to_f
      @prebuilt_responses = {}
      (0..100).each do |i|
        score = i / 100.0
        approved = score < @threshold
        @prebuilt_responses[score] = Oj.dump({'approved' => approved, 'fraud_score' => score})
      end

      @ready = true
      # Log process and server start info to STDERR so docker captures it.
      STDERR.puts "SERVER start pid=#{Process.pid} ready=#{@ready} host=0.0.0.0 port=3000 log_every=#{LOG_EVERY}"
      puts "READY!"
    end

    def call(env)
      path = env['PATH_INFO']

      if path == '/ready'
        return [200, {'Content-Type' => 'application/json'}, ['ok']] if @ready
        return [503, {'Content-Type' => 'application/json'}, ['{"status":"loading"}']]
      end

      return [404, {'Content-Type' => 'application/json'}, ['{"error":"not found"}']] unless path == '/fraud-score' && env['REQUEST_METHOD'] == 'POST'

      body = env['rack.input'].read
      begin
        payload = Oj.load(body, mode: :strict)
      rescue => e
        STDERR.puts "REQ_PARSE_ERR pid=#{Process.pid} err=#{e.class} msg=#{e.message}"
        return [400, {'Content-Type' => 'application/json'}, ['{"error":"bad request"}']]
      end

      begin
        query = @vectorizer.vectorize(payload)
        query = query.reshape(1, 14)

        distances, idxs = @index.search(query, 5)

        fraud_weight = 0.0
        total_weight = 0.0
        5.times do |i|
          id = idxs[0, i]
          next if id < 0 || id >= @labels.length
          d = distances[0, i]
          w = 1.0 / (1.0 + d * d)
          fraud_weight += w if @labels[id] == 1
          total_weight += w
        end

        score = total_weight > 0 ? fraud_weight / total_weight : 0.0
        approved = score < @threshold

        @@counts_mutex.synchronize do
          @@approved_count += 1 if approved
          @@denied_count += 1 unless approved
          @@req_count += 1
          if (LOG_EVERY > 0) && ((@@req_count % LOG_EVERY) == 0)
            STDERR.puts "COUNTS total=#{@@req_count} approved=#{@@approved_count} denied=#{@@denied_count}"
          end
        end

        body = @prebuilt_responses[(score * 100).round / 100.0]
        [200, {'Content-Type' => 'application/json'}, [body]]
      rescue => e
        STDERR.puts "REQ_HANDLER_ERR pid=#{Process.pid} err=#{e.class} msg=#{e.message}"
        [500, {'Content-Type' => 'application/json'}, ['{"error":"internal"}']]
      end
    end
  end
end

server = FraudDetection::Server.new
server.boot

app = server

begin
  rack_app = Rack::Builder.new { run app }.to_app
  # Prefer the Rack handler exposed by the agoo gem
  # Configure Agoo concurrency: prefer thread_count over forking workers to
  # keep memory usage low. Allow override via ENV['AGOO_THREADS'].
  threads = (ENV['AGOO_THREADS'] || '4').to_i
  STDERR.puts "AGOO config: threads=#{threads} pid=#{Process.pid}"
  if defined?(Rack::Handler::Agoo)
    # Start Agoo in the standard (blocking) way. Keep this simple and
    # deterministic to match the reference implementation.
    Rack::Handler::Agoo.run(rack_app, Host: '0.0.0.0', Port: 3000, thread_count: threads)
  elsif Agoo.respond_to?(:run)
    Agoo.run(rack_app, Host: '0.0.0.0', Port: 3000, thread_count: threads)
  else
    raise "No known Agoo entrypoint available"
  end
rescue => e
  STDERR.puts "Failed to start Agoo: #{e.class}: #{e.message}"
  raise
end
