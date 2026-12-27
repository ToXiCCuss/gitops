# The tools of the storage CronJobs (kubernetes/storage/kubectl)
FROM alpine:3.25
RUN apk add --no-cache bash coreutils curl findutils git jq openssl rclone restic sed
