# Stands for docker01: PostgreSQL with the local socket, sudo and the tools the role base installs
FROM postgres:18
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl git jq openssl python3 sudo yq && rm -rf /var/lib/apt/lists/*
