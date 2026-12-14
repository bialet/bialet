# Install library dependencies
# Pinned to the same Alpine the release builds and the musl check use: a
# floating `alpine:latest` changes the binary under an unchanged tag.
FROM alpine:3.25 AS base
RUN apk add --no-cache sqlite-dev curl tzdata

# Install compilation tools
FROM base AS build
RUN apk add --no-cache gcc make musl-dev openssl-dev curl-dev
COPY . /usr/src
WORKDIR /usr/src
RUN make clean && make

# Copy bialet binary
FROM base AS run
COPY --from=build /usr/src/build/bialet /usr/local/bin/bialet
EXPOSE 7001
ENTRYPOINT ["bialet", "-h", "0.0.0.0", "/var/www/"]
