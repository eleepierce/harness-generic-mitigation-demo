FROM alpine:3.19

RUN apk add --no-cache bash jq aws-cli

COPY ec2-ssm-run.sh /usr/local/bin/ec2-ssm-run.sh
RUN chmod +x /usr/local/bin/ec2-ssm-run.sh

COPY mitigation-entrypoint.sh /usr/local/bin/mitigation-entrypoint.sh
RUN chmod +x /usr/local/bin/mitigation-entrypoint.sh

ENTRYPOINT ["/usr/local/bin/mitigation-entrypoint.sh", "/usr/local/bin/ec2-ssm-run.sh"]
