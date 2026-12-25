# Stands for the pod of the CronJob postgresql-apply: the same image and packages, no sudo and no server
FROM alpine:3.25
RUN apk add --no-cache bash coreutils sed git curl jq yq-python openssl postgresql18-client python3
CMD ["sleep", "infinity"]
