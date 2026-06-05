#!/usr/bin/env ruby

$LOAD_PATH.unshift(File.expand_path('ext/fraud_detect', __dir__))
require 'fraud_detect'
require 'oj'
require 'socket'

norm = Oj.load(File.read('/app/references/normalization.json'))
model = Oj.load(File.read('/app/model_params.json'))
FraudDetect.load_model(
  model['feature'], model['threshold'],
  model['children_left'], model['children_right'],
  model['fraud_proba'],
  norm['amount_vs_avg_ratio'].to_f,
  norm['max_km'].to_f,
  norm['max_merchant_avg_amount'].to_f
)

threshold = (ENV['THRESHOLD'] || '0.4').to_f
responses = (0..100).map do |i|
  score = i / 100.0
  Oj.dump({'approved' => score < threshold, 'fraud_score' => score})
end

GC.disable if ENV['DISABLE_GC'] == '1'

THREADS = (ENV['AGOO_THREADS'] || '4').to_i
PORT = (ENV['PORT'] || '3000').to_i

server = TCPServer.new('0.0.0.0', PORT)
STDERR.puts "C_HTTP pid=#{Process.pid} threads=#{THREADS} port=#{PORT}"

responses_arr = responses

THREADS.times do
  Thread.new do
    loop do
      client = server.accept

      body = FraudDetect.read_http(client.fileno)
      if body
        idx = FraudDetect.score(body)
        FraudDetect.write_resp(client.fileno, responses_arr[idx])
      end
      client.close
    rescue EOFError, Errno::ECONNRESET, Errno::EPIPE, Errno::EBADF
      client.close rescue nil
    rescue => e
      client.close rescue nil
    end
  end
end

sleep
