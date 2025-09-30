package main

import (
	"crypto/tls"
	"fmt"
	"log"
	"net/http"
	"strings"
)

func getClientIP(r *http.Request) string {
	// Get the real client IP, handling various proxy headers
	clientIP := r.Header.Get("X-Forwarded-For")
	if clientIP != "" {
		// X-Forwarded-For can contain multiple IPs, take the first one
		if idx := strings.Index(clientIP, ","); idx != -1 {
			clientIP = clientIP[:idx]
		}
		return strings.TrimSpace(clientIP)
	}

	clientIP = r.Header.Get("X-Real-IP")
	if clientIP != "" {
		return clientIP
	}

	// Fallback to RemoteAddr (direct connection)
	clientIP = r.RemoteAddr
	if idx := strings.LastIndex(clientIP, ":"); idx != -1 {
		clientIP = clientIP[:idx]
	}
	return clientIP
}

func healthCheckHandler(w http.ResponseWriter, r *http.Request) {
	clientIP := getClientIP(r)
	log.Printf("Health check from client IP: %s", clientIP)

	// A very simple health check.
	w.WriteHeader(http.StatusOK)
	w.Header().Set("Content-Type", "application/json")
	fmt.Fprintf(w, `{"status":"ok","client_ip":"%s"}`, clientIP)
}

func redirectToHTTPS(w http.ResponseWriter, r *http.Request) {
	clientIP := getClientIP(r)
	log.Printf("HTTP redirect for client IP: %s", clientIP)
	http.Redirect(w, r, "https://"+r.Host+r.RequestURI, http.StatusMovedPermanently)
}

func main() {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", healthCheckHandler)     // Changed to /healthz for consistency
	mux.HandleFunc("/healthcheck", healthCheckHandler) // Keep backward compatibility

	// HTTP server for redirects
	go func() {
		httpMux := http.NewServeMux()
		httpMux.HandleFunc("/", redirectToHTTPS)
		log.Println("Starting HTTP redirect server on :80")
		log.Fatal(http.ListenAndServe(":80", httpMux))
	}()

	// Create a custom server with TLS configuration
	server := &http.Server{
		Addr:    ":443",
		Handler: mux,
		TLSConfig: &tls.Config{
			MinVersion: tls.VersionTLS12,
		},
	}

	log.Println("Starting HTTPS server on :443")
	// Listen for incoming connections and handle them.
	// We need to provide a cert and key file.
	err := server.ListenAndServeTLS("cert.pem", "key.pem")
	if err != nil {
		log.Fatalf("server failed to start: %v", err)
	}
}
