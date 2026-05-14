#!/bin/bash

# Accept architecture as first parameter, default to host architecture
HOST_ARCH=$(uname -m)
case "$HOST_ARCH" in
    x86_64) HOST_ARCH="amd64" ;;
    aarch64) HOST_ARCH="arm64" ;;
esac
ARCH="${1:-$HOST_ARCH}"
echo "Building for architecture: $ARCH"

#SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)
SCRIPT_DIR="$(cd "$(dirname "$0")/../../docker" && pwd)/"
echo "Dev Environment Script Directory: $SCRIPT_DIR"

# Use subshell to prevent changing the directory when called by parnet script
(
    cd "$SCRIPT_DIR" || exit

: <<'END'
    # Generate Python gRPC proto outputs
    source ~/python/envs/XXX/bin/activate

    python -m grpc tools.protoc -I../protos \
    --python_out=./python/ \
    --pyi_out=./python/ \
    --grpc_python_out=./python/ \
    ../protos/XXX.proto

    deactivate

    # See notes in READEME.md
    sed -i 's|import xxx_pb2 as xxx__pb2|from . import xxx_pb2 as xxx__pb2|g' ./python/xxx_pb2_grpc.py
END

    #cp -r ~/repos/aos_prelab .
    #cp -r ~/repos/aos_pr3 .
    #cp -r ~/repos/aos_pr4 .
    cp ../python/requirements.txt .
    # Docker Desktop Version (with buildx)
    
    # The following two commands both worked
    #docker buildx build --no-cache --progress=plain --platform linux/arm64 -f Dockerfile.arm64 -t mr-dev-env:latest .
    #docker buildx build --progress=plain --platform linux/arm64 -f Dockerfile.test -t mr-dev-env-test:latest .
    docker buildx build \
        --progress=plain \
        --platform linux/"$ARCH" \
        --build-arg TARGETPLATFORM=linux/"$ARCH" \
        --build-arg NPROC=6 \
        --build-arg DOCKERUSER=steve \
        --build-arg TZ=America/Chicago \
        -f Dockerfile.ubuntu22 \
        -t dev-env:latest .

    #docker buildx build --no-cache --progress=plain --platform linux/amd64,linux/arm64 -f Dockerfile -t mr-dev-env:latest .
    #docker buildx build --no-cache --progress=plain --platform linux/amd64,linux/arm64 -f Dockerfile -t mr-dev-env:latest .
    #docker buildx build --progress=plain --platform linux/amd64,linux/arm64 --build-arg TARGETPLATFORM=linux/arm64 -f Dockerfile -t mr-dev-env:latest .
    #--build-arg TARGETPLATFORM=linux/arm64
    # Colima version (without buildx)
    #docker build --no-cache --progress=plain --platform linux/arm64 -f Dockerfile -t mr-dev-env:latest .
    #docker build --progress=plain --platform linux/arm64 -f Dockerfile -t mr-dev-env:latest .
    #rm -rf aos_prelab
    #rm -rf aos_pr3
    #rm -rf aos_pr4
    rm requirements.txt
)
