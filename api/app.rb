#!/usr/bin/env ruby

$LOAD_PATH.unshift(File.expand_path('ext/fraud_detect', __dir__))
require 'fraud_detect'
require 'oj'
require 'agoo'

module FraudDetection
  class Server
    def initialize
      @prebuilt_responses = nil
      @ready = false
    end

    begin
      nofile = `cat /proc/sys/fs/file-max 2>/dev/null`.strip
      somax = `cat /proc/sys/net/core/somaxconn 2>/dev/null`.strip
      STDERR.puts "SYS_LIMITS file_max=#{nofile} somaxconn=#{somax} pid=#{Process.pid}"
    rescue => _e
    end

    def boot
      puts "Loading normalization..."
      norm = Oj.load(File.read('/app/references/normalization.json'))

      puts "Loading model params..."
      model = Oj.load(File.read('/app/model_params.json'))

      puts "Loading model into C extension..."
      FraudDetect.load_model(
        model['feature'], model['threshold'],
        model['children_left'], model['children_right'],
        model['fraud_proba'],
        norm['amount_vs_avg_ratio'].to_f,
        norm['max_km'].to_f,
        norm['max_merchant_avg_amount'].to_f
      )

      threshold = (ENV['THRESHOLD'] || '0.4').to_f
      @prebuilt_responses = (0..100).map do |i|
        score = i / 100.0
        Oj.dump({'approved' => score < threshold, 'fraud_score' => score})
      end

      @headers = { 'Content-Type' => 'application/json' }
      @ok_resp = [200, @headers, ['ok']]
      @loading_resp = [503, @headers, ['{"status":"loading"}']]

      warmup

      @ready = true
      if ENV['DISABLE_GC'] == '1'
        GC.disable
        STDERR.puts "GC disabled (DISABLE_GC=1)"
      end
      STDERR.puts "SERVER start pid=#{Process.pid}"
      puts "READY!"
    end

    def warmup
      path = '/app/references/example-payloads.json'
      rounds = (ENV['WARMUP'] || '10').to_i
      return unless rounds > 0 && File.exist?(path)

      bodies = Oj.load(File.read(path)).map { |p| Oj.dump(p) }
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC, :microsecond)
      rounds.times { bodies.each { |b| FraudDetect.score(b) } }
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC, :microsecond) - t0
      STDERR.puts "WARMUP #{rounds}x#{bodies.size}=#{rounds * bodies.size} in #{elapsed}us"
    end

    def call(env)
      path = env['PATH_INFO']
      if path == '/fraud-score'
        idx = FraudDetect.score(env['rack.input'].read)
        [200, @headers, [@prebuilt_responses[idx]]]
      elsif path == '/ready'
        @ready ? @ok_resp : @loading_resp
      else
        @ok_resp
      end
    rescue => e
      STDERR.puts "REQ_ERR pid=#{Process.pid} #{e.class} #{e.message}"
      [500, @headers, ['{"error":"err"}']]
    end
  end
end

server = FraudDetection::Server.new
server.boot

threads = (ENV['AGOO_THREADS'] || '4').to_i
STDERR.puts "AGOO config: threads=#{threads} pid=#{Process.pid}"

api_port = (ENV['PORT'] || '3000').to_i
Agoo::Server.init(api_port, '.', thread_count: threads)
Agoo::Server.handle(nil, '**', server)
Agoo::Server.start
sleep
