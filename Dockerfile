# Start with a Go base image
FROM golang:1.23-alpine

# Set the working directory
WORKDIR /app

# Install openssl
RUN apk add --no-cache openssl

# Generate self-signed certificate
RUN openssl req -x509 -newkey rsa:4096 -keyout key.pem -out cert.pem -sha256 -days 365 -nodes -subj "/CN=localhost"

# Copy go.mod and go.sum
COPY go.mod ./
# Download dependencies
RUN go mod download

# Copy the source code
COPY *.go ./

# Build the Go app
RUN go build -o /httpfromtcp

# Expose the port the app runs on
EXPOSE 443

# Command to run the executable
CMD ["/httpfromtcp"]
