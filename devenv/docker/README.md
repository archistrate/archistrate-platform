## Apple Silicon (ARM64 architecture) Changes to Dockerfile build
* Dockerfile requires the following changes to successfully build on Apple silicon:
    
    * `--platform=linux/arm64` was required as an argument when specifying a base image in both the builder and final build in the Dockerfile
    * The following modification was required to the docker build command (These will likely not be able to run on amd64 architecture because the Dockerfile is requesting base images for the arm64 platform, which will override the amd64 build):
        * when using Docker Desktop on a Mac:
        `docker buildx build --progress=plain --platform linux/amd64,linux/arm64 -f Dockerfile -t mr-dev-env:latest .`
        * when using Colima and Docker engine:
        `docker build --progress=plain --platform linux/arm64 -f Dockerfile -t mr-dev-env:latest .`
    * cmake for Linux aarch64 for building gRPC for C++ was required:
    `RUN wget -q -O cmake-linux.sh https://github.com/Kitware/CMake/releases/download/v3.30.6/cmake-3.30.6-linux-aarch64.sh`. A commented out line above this line contains the version for Linux x86_64.

    Modify / remove these changes if you are running on Linux an AMD65 architecture.

## Exec into container through Docker Run
`
docker run --rm -it  --entrypoint /bin/bash mr-dev-env-test:latest
`

If mounting local directory to container directory:
`
docker run --rm -it  --entrypoint --mount type=bind,source=/Users/stevenenglehardt/repos/aos_pr4,destination=/home/steve/repos/aos_pr4 /bin/bash mr-dev-env-test:latest
`
