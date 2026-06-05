FROM --platform=linux/amd64 ruby:3.3-bookworm

RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY api/Gemfile .
RUN bundle config set --local path 'vendor/bundle' && \
    bundle install --jobs 4 --retry 3

COPY ext ./ext
RUN cd ext/fraud_detect && \
    ruby extconf.rb && \
    make -j$(nproc) && \
    rm -f *.o

COPY api/*.rb .
COPY references/normalization.json references/mcc_risk.json references/example-payloads.json ./references/
COPY model_params.json ./

ENV RUBY_GC_HEAP_GROWTH_MAX_SLOTS=40000
ENV RUBY_GC_HEAP_INIT_SLOTS=40000
ENV RUBY_GC_MALLOC_LIMIT=16000000
ENV MALLOC_ARENA_MAX=2
ENV RUBY_YJIT_ENABLE=1
ENV RUBY_YJIT_EXEC_MEM_SIZE=8

EXPOSE 3000

CMD ["bundle", "exec", "ruby", "raw_server.rb"]
