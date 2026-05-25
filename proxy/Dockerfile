FROM rust:alpine AS builder
RUN apk add --no-cache musl-dev
WORKDIR /app
COPY Cargo.toml .
COPY src/ src/
RUN cargo build --release

FROM alpine:3.19
COPY --from=builder /app/target/release/rinha-proxy /rinha-proxy
EXPOSE 9999
CMD ["/rinha-proxy"]
