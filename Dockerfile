FROM alpine:3.19

RUN apk add --no-cache bash curl jq \
    && wget -q https://dl.min.io/client/mc/release/linux-amd64/mc -O /usr/local/bin/mc \
    && chmod +x /usr/local/bin/mc

COPY scripts/kots-version-trim.sh /usr/local/bin/kots-version-trim.sh
RUN chmod +x /usr/local/bin/kots-version-trim.sh

ENTRYPOINT ["/usr/local/bin/kots-version-trim.sh"]
