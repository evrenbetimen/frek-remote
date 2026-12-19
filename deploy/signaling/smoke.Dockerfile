# syntax=docker/dockerfile:1
#
# The smoke test in a 60 MB box, for deployers who do not have Node 22+.
# Build from this directory (`deploy/signaling`):
#   docker build -f smoke.Dockerfile -t frek-signaling-smoke .
#   docker run --rm frek-signaling-smoke wss://signal.example.com/ws
#
# It needs no files beyond smoke.mjs and no npm dependencies.
FROM node:22-alpine

WORKDIR /smoke
COPY smoke.mjs ./smoke.mjs

# Unprivileged, as in the server image.
USER node

ENTRYPOINT ["node", "/smoke/smoke.mjs"]
