FROM golang:1.24-alpine AS builder

WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./

RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/mock-gpu-plugin .

FROM alpine:3.21
RUN apk --no-cache add ca-certificates

COPY --from=builder /out/mock-gpu-plugin /usr/local/bin/mock-gpu-plugin

EXPOSE 9400/tcp 8443/tcp 8095/tcp
ENTRYPOINT ["/usr/local/bin/mock-gpu-plugin"]
