# Fast, Render-Free-Tier-safe Dockerfile for Rapid Rush
# Compiles the lightweight Rust Axum WebSocket server and serves the pre-built
# Bevy 0.15 WebAssembly (WebGL2) bundle + PBR assets from ./static.

FROM rust:1-slim-bookworm AS builder

WORKDIR /app
COPY Cargo.toml Cargo.lock* ./
COPY src ./src

# Limit parallel codegen jobs so Render Free Tier (512 MB RAM) never OOMs
ENV CARGO_BUILD_JOBS=2
RUN cargo build --release

FROM debian:bookworm-slim AS runtime
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY --from=builder /app/target/release/rapid-rush /app/rapid-rush
COPY static /app/static

ENV PORT=3000
ENV STATIC_DIR=/app/static
EXPOSE 3000

CMD ["/app/rapid-rush"]
