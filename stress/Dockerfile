# Copyright 2026 Google LLC
# SPDX-License-Identifier: Apache-2.0

FROM golang:1.26 AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /pgstress ./cmd/pgstress

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /pgstress /pgstress
# Use numeric UID/GID (distroless nonroot = 65532) so kubelet can verify
# runAsNonRoot: true without inspecting /etc/passwd inside the image.
USER 65532:65532
ENTRYPOINT ["/pgstress"]
