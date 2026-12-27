# The relay that lets a phone reach its Mac from any network. See main.go for what it cannot see.
FROM golang:1.26-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /link-relay .

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /link-relay /link-relay
EXPOSE 8080 8443
HEALTHCHECK --interval=20s --timeout=5s --start-period=5s CMD ["/link-relay", "-healthcheck"]
ENTRYPOINT ["/link-relay"]
