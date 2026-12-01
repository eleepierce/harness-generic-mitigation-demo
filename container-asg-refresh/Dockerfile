FROM alpine:3.19

RUN apk add --no-cache bash jq aws-cli

COPY asg-refresh.sh /usr/local/bin/asg-refresh.sh
RUN chmod +x /usr/local/bin/asg-refresh.sh

COPY mitigation-entrypoint.sh /usr/local/bin/mitigation-entrypoint.sh
RUN chmod +x /usr/local/bin/mitigation-entrypoint.sh

ENTRYPOINT ["/usr/local/bin/mitigation-entrypoint.sh", "/usr/local/bin/asg-refresh.sh"]
