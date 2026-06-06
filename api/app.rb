#!/usr/bin/env ruby

require 'oj'
require 'agoo'
require 'rack'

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

      vec = [0.0] * 14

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
      @vectorizer = nil
      @feature = nil
      @threshold = nil
      @children_left = nil
      @children_right = nil
      @fraud_proba = nil
      @ready = false

      @resp_approved = '{"approved":true,"fraud_score":0.0}'.freeze
      @resp_denied = '{"approved":false,"fraud_score":1.0}'.freeze
    end

    begin
      nofile = `cat /proc/sys/fs/file-max 2>/dev/null`.strip
      somax = `cat /proc/sys/net/core/somaxconn 2>/dev/null`.strip
      STDERR.puts "SYS_LIMITS file_max=#{nofile} somaxconn=#{somax} pid=#{Process.pid}"
    rescue => _e
    end

    @@counts_mutex = Mutex.new
    @@approved_count = 0
    @@denied_count = 0
    @@req_count = 0

    LOG_EVERY = (ENV['LOG_EVERY'] || '100').to_i

    def boot
      puts "Loading MCC risk..."
      mcc_data = Oj.load(File.read('/app/references/mcc_risk.json'))

      puts "Loading normalization..."
      norm_data = Oj.load(File.read('/app/references/normalization.json'))

      puts "Loading model params..."
      model = Oj.load(File.read('/app/model_params.json'))
      @feature = model['feature']
      @threshold = model['threshold']
      @children_left = model['children_left']
      @children_right = model['children_right']
      @fraud_proba = model['fraud_proba']

      puts "Creating vectorizer..."
      @vectorizer = Vectorizer.new(mcc_data, norm_data)

      @response_threshold = (ENV['THRESHOLD'] || '0.4').to_f
      @prebuilt_responses = {}
      (0..100).each do |i|
        score = i / 100.0
        approved = score < @response_threshold
        @prebuilt_responses[score] = Oj.dump({'approved' => approved, 'fraud_score' => score})
      end

      @ready = true
      if ENV['DISABLE_GC'] == '1'
        GC.disable
        STDERR.puts "GC disabled (DISABLE_GC=1)"
      end
      STDERR.puts "SERVER start pid=#{Process.pid} ready=#{@ready} host=0.0.0.0 port=3000 log_every=#{LOG_EVERY}"
      puts "READY!"
    end

    def fraud_score(vector)
      node = 0
      while (f = @feature[node]) >= 0
        node = vector[f] <= @threshold[node] ? @children_left[node] : @children_right[node]
      end
      @fraud_proba[node]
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
        score = fraud_score(query)
        approved = score < @response_threshold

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
  threads = (ENV['AGOO_THREADS'] || '4').to_i
  STDERR.puts "AGOO config: threads=#{threads} pid=#{Process.pid}"
  if defined?(Rack::Handler::Agoo)
    Rack::Handler::Agoo.run(rack_app, host: '0.0.0.0', port: 3000, thread_count: threads)
  elsif Agoo.respond_to?(:run)
    Agoo.run(rack_app, host: '0.0.0.0', port: 3000, thread_count: threads)
  else
    raise "No known Agoo entrypoint available"
  end
rescue => e
  STDERR.puts "Failed to start Agoo: #{e.class}: #{e.message}"
  raise
end
