# Cross-compiles ankikobo for Kobo e-readers (32-bit ARM, static musl binary).
FROM ghcr.io/rust-cross/rust-musl-cross:armv7-musleabihf
ARG PROTOC_VERSION=29.3
RUN apt-get update && apt-get install -y --no-install-recommends curl unzip ca-certificates \
 && curl -fsSL -o /tmp/protoc.zip https://github.com/protocolbuffers/protobuf/releases/download/v${PROTOC_VERSION}/protoc-${PROTOC_VERSION}-linux-x86_64.zip \
 && unzip -q /tmp/protoc.zip -d /usr/local bin/protoc 'include/*' && rm /tmp/protoc.zip \
 && rm -rf /var/lib/apt/lists/*
