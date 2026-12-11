# The stock host never pulls/builds an image during a task. Prepare this cache
# explicitly; each replay resolves the local name to its immutable image id.
FROM python:3.13-alpine@sha256:758d04216452bb905dc25d2c34792b88c111eb4306b754a4cabb655293fca8a5
RUN apk add --no-cache make bash git
