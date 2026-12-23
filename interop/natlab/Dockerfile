# The NAT lab's image. run.sh builds it from a context that holds only what is copied here.
FROM node:22-bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends iproute2 iptables conntrack procps && rm -rf /var/lib/apt/lists/*
WORKDIR /lab
COPY app/engine/package.json app/engine/package-lock.json app/engine/
RUN cd app/engine && npm ci --no-audit --no-fund
COPY . .
ENTRYPOINT ["node", "interop/natlab/lab.js"]
