#!/usr/bin/env bash
set -euo pipefail

if [[ $# -gt 1 ]]; then
    printf 'Usage: bash %s [PROJECT_ID]\n' "$0" >&2
    exit 2
fi

project=${1:-}
service=jerico
cpu=${CLOUD_RUN_CPU:-1}
memory=${CLOUD_RUN_MEMORY:-512Mi}
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)

for dependency in go gcloud curl sha256sum unzip awk grep tee; do
    if ! command -v "$dependency" >/dev/null; then
        printf 'Missing required command: %s\n' "$dependency" >&2
        exit 1
    fi
done

if [[ -z $project ]]; then
    project=$(gcloud config get-value project --quiet 2>/dev/null) || project=
    if [[ -z $project || $project == '(unset)' ]]; then
        project=${GOOGLE_CLOUD_PROJECT:-}
    fi
fi
if [[ -z $project || $project == '(unset)' ]]; then
    printf 'Select a project in Cloud Shell or run gcloud config set project PROJECT_ID.\n' >&2
    exit 2
fi

vless_uuid='9398e566-4a09-4219-ba74-aad118f261ce'
uuid_pattern='^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$'
if [[ ! $vless_uuid =~ $uuid_pattern || $vless_uuid == '00000000-0000-0000-0000-000000000000' ]]; then
    printf 'VLESS_UUID must be a private, nonzero UUID.\n' >&2
    exit 2
fi

preferred_region=$(gcloud config get-value run/region --quiet 2>/dev/null) || preferred_region=
if [[ $preferred_region == '(unset)' ]]; then
    preferred_region=
fi

retry_location_errors=false
if ! service_regions=$(gcloud run services list --project "$project" --quiet \
    --format='value(metadata.name,metadata.labels."cloud.googleapis.com/location")' |
    awk -F '\t' -v name="$service" '$1 == name { if ($2 == "") exit 1; if (!seen[$2]++) print $2 }'); then
    if [[ -z $preferred_region ]]; then
        printf 'Cloud Run region lookup failed. Set a region with gcloud config set run/region REGION and rerun.\n' >&2
        exit 2
    fi
    printf 'Cloud Run service lookup failed. Using the configured region %s.\n' "$preferred_region" >&2
    regions=("$preferred_region")
elif [[ -z $service_regions ]]; then
    if ! supported_regions=$(gcloud run regions list --project "$project" --quiet --format='value(locationId)'); then
        printf 'Could not list supported Cloud Run regions.\n' >&2
        exit 2
    fi
    mapfile -t regions < <(awk -v preferred="$preferred_region" '
        NF && !seen[$0]++ { region[++count] = $0 }
        END {
            if (preferred in seen) print preferred
            if (preferred != "us-central1" && "us-central1" in seen) print "us-central1"
            for (i = 1; i <= count; i++) {
                if (region[i] != preferred && region[i] != "us-central1") print region[i]
            }
        }
    ' <<< "$supported_regions")
    if [[ ${#regions[@]} -eq 0 ]]; then
        printf 'Cloud Run returned no supported regions.\n' >&2
        exit 2
    fi
    retry_location_errors=true
elif [[ $service_regions != *$'\n'* ]]; then
    regions=("$service_regions")
elif [[ -n $preferred_region ]] && grep -Fxq -- "$preferred_region" <<< "$service_regions"; then
    regions=("$preferred_region")
else
    printf 'Service %s exists in multiple regions. Set an existing region with gcloud config set run/region REGION.\n' "$service" >&2
    exit 2
fi

work_dir=$(mktemp -d)
source_dir="$work_dir/source"
deploy_log="$work_dir/deploy.log"
cleanup() {
    rm -f -- "$deploy_log" "$work_dir/xray.zip" "$source_dir/xray" "$source_dir/jerico-vless" \
        "$work_dir/build/go.mod" "$work_dir/build/main.go"
    rmdir -- "$source_dir" "$work_dir/build" "$work_dir" 2>/dev/null || true
}
trap cleanup EXIT
mkdir -- "$source_dir"

xray_version=26.11.9
xray_sha256=b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82
curl --fail --silent --show-error --location --proto '=https' --retry 3 \
    --output "$work_dir/xray.zip" \
    "https://github.com/XTLS/Xray-core/releases/download/v${xray_version}/Xray-linux-64.zip"
(
    cd -- "$work_dir"
    printf '%s  xray.zip\n' "$xray_sha256" | sha256sum --check
)
unzip -p "$work_dir/xray.zip" xray > "$source_dir/xray"
chmod 755 "$source_dir/xray"

# The bundled copy can be used when this script is run by itself in Cloud Shell.
build_dir=$script_dir
if [[ ! -f "$build_dir/go.mod" || ! -f "$build_dir/main.go" ]]; then
    build_dir="$work_dir/build"
    mkdir -- "$build_dir"
    cat > "$build_dir/go.mod" <<'JERICO_GO_MOD'
module jerico-vless

go 1.26
JERICO_GO_MOD
    cat > "$build_dir/main.go" <<'JERICO_GO_SOURCE'
package main

import (
	"context"
	"crypto/subtle"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
)

const (
	vlessPath = "/vless"
	xrayHost  = "127.0.0.1"
	xrayPort  = 10000
)

const xrayConfig = `{
  "log": {"loglevel": "warning", "access": "none"},
  "inbounds": [{
    "listen": %q,
    "port": %d,
    "protocol": "vless",
    "settings": {"users": [{"id": %q}], "decryption": "none"},
    "streamSettings": {
      "method": "websocket",
      "wsSettings": {"path": %q}
    }
  }],
  "outbounds": [{
    "protocol": "freedom",
    "settings": {
      "targetStrategy": "ForceIP",
      "finalRules": [{
        "action": "block",
        "ip": [
          "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8",
          "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16",
          "224.0.0.0/4", "240.0.0.0/4",
          "::/128", "::1/128", "64:ff9b::/96", "64:ff9b:1::/48",
          "fc00::/7", "fe80::/10", "ff00::/8"
        ]
      }]
    }
  }]
}`

var uuidPattern = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)

func xrayExecutable() string {
	if executable, err := os.Executable(); err == nil {
		bundled := filepath.Join(filepath.Dir(executable), "xray")
		if info, err := os.Stat(bundled); err == nil && info.Mode().IsRegular() {
			return bundled
		}
	}
	return "xray"
}

func serveVLESSLink(w http.ResponseWriter, r *http.Request, uuid string) {
	w.Header().Set("Cache-Control", "no-store")
	user, password, ok := r.BasicAuth()
	if !ok || user != "jerico" || subtle.ConstantTimeCompare([]byte(password), []byte("jerico")) != 1 {
		w.Header().Set("WWW-Authenticate", `Basic realm="Jerico VLESS"`)
		http.Error(w, "VLESS link requires sign-in", http.StatusUnauthorized)
		return
	}

	origin, err := url.Parse("http://" + r.Host)
	if err != nil || origin.Hostname() == "" {
		http.Error(w, "Invalid request host", http.StatusBadRequest)
		return
	}

	port := origin.Port()
	security := "none"
	defaultPort := "80"
	if r.TLS != nil || strings.EqualFold(r.Header.Get("X-Forwarded-Proto"), "https") {
		security = "tls"
		defaultPort = "443"
	}
	if port == "" {
		port = defaultPort
	}

	query := url.Values{
		"encryption": {"none"},
		"path":       {vlessPath},
		"security":   {security},
		"type":       {"ws"},
	}
	link := url.URL{
		Scheme:   "vless",
		User:     url.User(uuid),
		Host:     net.JoinHostPort(origin.Hostname(), port),
		RawQuery: query.Encode(),
		Fragment: "Jerico VLESS",
	}
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	fmt.Fprintln(w, link.String())
}

func waitForXray(ctx context.Context, address string, done <-chan struct{}) error {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	retry := time.NewTicker(50 * time.Millisecond)
	defer retry.Stop()

	dialer := net.Dialer{Timeout: time.Second}
	for {
		conn, err := dialer.DialContext(ctx, "tcp", address)
		if err == nil {
			conn.Close()
			return nil
		}
		select {
		case <-done:
			return fmt.Errorf("Xray exited before its VLESS listener became ready")
		case <-ctx.Done():
			return ctx.Err()
		case <-retry.C:
		}
	}
}

func main() {
	if err := run(); err != nil {
		log.Fatal(err)
	}
}

func run() error {
	uuid := strings.TrimSpace(os.Getenv("VLESS_UUID"))
	if !uuidPattern.MatchString(strings.ToLower(uuid)) || uuid == "00000000-0000-0000-0000-000000000000" {
		return fmt.Errorf("VLESS_UUID must be set to a private, nonzero UUID")
	}

	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	listener, err := net.Listen("tcp", ":"+port)
	if err != nil {
		return fmt.Errorf("listen for HTTP: %w", err)
	}
	defer listener.Close()

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	backendPort := xrayPort
	if listener.Addr().(*net.TCPAddr).Port == backendPort {
		backendPort++
	}
	xrayAddr := fmt.Sprintf("%s:%d", xrayHost, backendPort)
	xray := exec.CommandContext(ctx, xrayExecutable(), "run", "-c", "stdin:")
	xray.Stdin = strings.NewReader(fmt.Sprintf(xrayConfig, xrayHost, backendPort, uuid, vlessPath))
	xray.Stdout = os.Stdout
	xray.Stderr = os.Stderr
	if err := xray.Start(); err != nil {
		return fmt.Errorf("start Xray: %w", err)
	}
	var xrayErr error
	xrayDone := make(chan struct{})
	go func() {
		xrayErr = xray.Wait()
		close(xrayDone)
	}()
	defer func() {
		stop()
		<-xrayDone
	}()
	if err := waitForXray(ctx, xrayAddr, xrayDone); err != nil {
		if ctx.Err() != nil {
			return nil
		}
		return fmt.Errorf("start VLESS service: %w", err)
	}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		fmt.Fprint(w, "ok")
	})
	mux.HandleFunc("GET /jerico", func(w http.ResponseWriter, r *http.Request) {
		serveVLESSLink(w, r, uuid)
	})
	xrayURL := &url.URL{Scheme: "http", Host: xrayAddr}
	mux.Handle("GET "+vlessPath, &httputil.ReverseProxy{
		Rewrite: func(request *httputil.ProxyRequest) {
			request.SetURL(xrayURL)
		},
	})

	server := &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: 5 * time.Second,
	}
	serverDone := make(chan error, 1)
	go func() {
		serverDone <- server.Serve(listener)
	}()

	select {
	case err := <-serverDone:
		return err
	case <-xrayDone:
		if ctx.Err() == nil {
			return fmt.Errorf("Xray stopped unexpectedly: %v", xrayErr)
		}
	case <-ctx.Done():
	}

	shutdown, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	return server.Shutdown(shutdown)
}
JERICO_GO_SOURCE
fi

(
    cd -- "$build_dir"
    CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags='-s -w' \
        -o "$source_dir/jerico-vless" .
)

for region in "${regions[@]}"; do
    printf 'Deploying %s to project %s in %s with %s vCPU and %s of RAM.\n' "$service" "$project" "$region" "$cpu" "$memory"
    if gcloud beta run deploy "$service" \
        --project "$project" \
        --region "$region" \
        --allow-unauthenticated \
        --cpu "$cpu" \
        --memory "$memory" \
        --source "$source_dir" \
        --no-build \
        --base-image=osonly24 \
        --command=./jerico-vless \
        --update-env-vars "VLESS_UUID=$vless_uuid" 2>&1 | tee "$deploy_log"; then
        exit 0
    else
        deploy_status=$?
    fi

    if [[ $retry_location_errors != true ]] ||
        ! grep -Fq 'constraints/gcp.resourceLocations' "$deploy_log" ||
        ! grep -Eq 'uploadSource|BlobService1\.CreateBucket' "$deploy_log"; then
        exit "$deploy_status"
    fi
    printf 'Project location policy rejected the source upload in %s.\n' "$region" >&2
done

printf 'The project location policy rejected source uploads in every attempted Cloud Run region.\n' >&2
exit "$deploy_status"
