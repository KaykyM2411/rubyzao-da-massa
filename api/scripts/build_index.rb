#!/usr/bin/env ruby
require 'zlib'
require 'oj'
require 'numo/narray'
require 'faiss'

TRAIN_COUNT = (ENV['TRAIN_COUNT'] || '100000').to_i
NLIST = (ENV['FAISS_NLIST'] || '1024').to_i

REFS_DIR = ENV['REFS_DIR'] || '/app/references'
OUT_PATH = ENV['OUT'] || File.join(REFS_DIR, 'faiss_index.ivf')

puts "Building FAISS IVFPQ index: train_count=#{TRAIN_COUNT}, nlist=#{NLIST}, refs=#{REFS_DIR}, out=#{OUT_PATH}"

vectors = []
labels = []

refs_file = File.join(REFS_DIR, 'references.json.gz')
unless File.exist?(refs_file)
  STDERR.puts "references file not found: #{refs_file}"
  exit 1
end

gz = Zlib::GzipReader.open(refs_file)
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
          if data.is_a?(Hash)
            v = data['vector']
            if v.is_a?(Array)
              vectors << v
              labels << (data['label'] == 'fraud' ? 1 : 0)
            end
          elsif data.is_a?(Array)
            data.each do |d|
              break if vectors.length >= TRAIN_COUNT
              v = d['vector']
              if v.is_a?(Array)
                vectors << v
                labels << (d['label'] == 'fraud' ? 1 : 0)
              end
            end
          end
        rescue => e
          STDERR.puts "parse error: #{e.class}: #{e.message}"
        end
        buf = ''
        in_obj = false
        count += 1
        break if vectors.length >= TRAIN_COUNT
      end
    end
  end
end
gz.close

puts "Collected #{vectors.length} vectors"
if vectors.empty?
  raise 'no vectors collected'
end

puts "Writing labels.json..."
File.write(File.join(REFS_DIR, 'labels.json'), Oj.dump(labels, mode: :strict))

train_mat = Numo::SFloat[*vectors]

puts "Training FAISS IndexIVFFlat (d=14, nlist=#{NLIST})..."
quantizer = Faiss::IndexFlatL2.new(14)
idx = Faiss::IndexIVFFlat.new(quantizer, 14, NLIST)
idx.train(train_mat)

puts "Adding vectors to index..."
idx.add(train_mat)
idx.nprobe = 8

if idx.respond_to?(:save)
  idx.save(OUT_PATH)
   puts "Saved index to #{OUT_PATH}"
else
  STDERR.puts "index save API not available"
end
