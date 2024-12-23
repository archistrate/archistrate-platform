#!/bin/bash

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)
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

    cp -r ../../aos_prelab .
    cp -r ../../aos_pr3 .
    cp -r ../../aos_pr4 .
    docker build -f Dockerfile -t rustmr-dev-env:latest .
    rm -rf aos_prelab
    rm -rf aos_pr3
    rm -rf aos_pr4
    
)