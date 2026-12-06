# 构建阶段
FROM golang:1.26-alpine AS builder
WORKDIR /app

ARG GOPROXY=https://proxy.golang.org,direct
RUN go env -w GOPROXY=${GOPROXY}

ARG DERP_VERSION=v1.80.0
RUN go install tailscale.com/cmd/derper@${DERP_VERSION}

# 运行阶段
FROM alpine:3.20
# dl-cdn.alpinelinux.org 在国内云服务器被墙时，通过 .env 的 ALPINE_MIRROR 换镜像
ARG ALPINE_MIRROR=
RUN if [ -n "${ALPINE_MIRROR}" ]; then \
        sed -i "s|https://dl-cdn.alpinelinux.org|${ALPINE_MIRROR}|g" /etc/apk/repositories; \
    fi \
    && apk add --no-cache ca-certificates
COPY --from=builder /go/bin/derper /usr/local/bin/derper
CMD ["derper"]
