FROM golang:1.23-bookworm AS build
WORKDIR /src

# Copy module files and download dependencies
COPY go.mod go.sum ./
RUN go mod download

# Copy source and tidy up
COPY . .
RUN go mod tidy

# Build static Linux binary
ENV CGO_ENABLED=0 GOOS=linux
RUN go build -trimpath -ldflags="-s -w" -o /out/server .

########################
# 2) Runtime stage (Bookworm slim)
########################
FROM debian:bookworm-slim

# Install only minimal runtime deps
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates tzdata \
    && rm -rf /var/lib/apt/lists/*

# Add a non-root user
ARG APPUSER=app
RUN useradd --create-home --shell /usr/sbin/nologin ${APPUSER}

# Default port/env
ENV ADDR=:8443
EXPOSE 8443

# Copy binary from builder
COPY --from=build /out/server /usr/local/bin/server

# Copy cert and key for dev
COPY cert.crt key.key /app/

# Drop privileges
USER ${APPUSER}

# Start the server
ENTRYPOINT ["/usr/local/bin/server"]