# TODO: Switch user steve, TZ, #proc to env variables passed to the docker build command
ARG DEBIAN_FRONTEND=noninteractive
ARG NPROC=4
ARG DOCKERUSER=steve
ARG TZ=America/Chicago
ARG PYTHON_VERSION=3.11.9
ARG PYTHON_VERSION_SHORT=311
ARG PYTHON_VERSION_MAJOR=3.11
ARG GRPC_CURL_VERSION=1.8.8
ARG MY_INSTALL_DIR="/home/${DOCKERUSER}/.local"
ARG MY_REPOS_DIR="/home/${DOCKERUSER}/repos"

FROM ubuntu:22.04 AS builder

ARG DEBIAN_FRONTEND
ARG NPROC
ARG DOCKERUSER
ARG TZ
ARG PYTHON_VERSION
ARG PYTHON_VERSION_SHORT
ARG PYTHON_VERSION_MAJOR
ARG GRPC_CURL_VERSION
ARG MY_INSTALL_DIR
ARG MY_REPOS_DIR

# Install Python from Source (first install dependencies)
RUN apt-get update && apt-get install -qq \
    curl \
    gcc \
    libbz2-dev \
    libev-dev \
    libffi-dev \
    libgdbm-dev \
    liblzma-dev \
    libncurses-dev \
    libreadline-dev \
    libsqlite3-dev \
    libssl-dev \
    make \
    tk-dev \
    wget \
    zlib1g-dev \
    # The following are not strictly required, but set the system up cleanly for the altinstall command
    python3 \
    python3-pip \
    python3-venv

# Install Python >= 3.11 to Support Python asyncio TaskGroups
# https://stackoverflow.com/questions/72102435/how-to-install-python-3-6-on-ubuntu-22-04
# https://stackoverflow.com/questions/70395169/how-to-install-python-3-6-on-ubuntu-21-10
WORKDIR /opt
RUN wget "https://www.python.org/ftp/python/${PYTHON_VERSION}/Python-${PYTHON_VERSION}.tgz"
RUN tar -xzf "Python-${PYTHON_VERSION}.tgz" -C /opt/ \
    && rm "Python-${PYTHON_VERSION}.tgz"
WORKDIR "/opt/Python-${PYTHON_VERSION}"
# https://docs.python.org/3/using/configure.html
# To build Python in debug mode use argument --with-pydebug
RUN ./configure \
    --prefix=/opt/python/${PYTHON_VERSION} \
    --enable-shared \
    --enable-optimizations \
    --enable-ipv6 \
    --with-lto \
    LDFLAGS=-Wl,-rpath=/opt/python/${PYTHON_VERSION}/lib,--disable-new-dtags
RUN make -j ${NPROC}
# altinstall is important to avoid overwriting the system Python
RUN make altinstall

WORKDIR /opt

RUN curl -O https://bootstrap.pypa.io/get-pip.py
RUN /opt/python/${PYTHON_VERSION}/bin/python${PYTHON_VERSION_MAJOR} get-pip.py && rm get-pip.py


FROM ubuntu:22.04

# What to change this to when we move to Apache open source?
LABEL maintainer="Steve Englehardt <30219769+senglehardt@users.noreply.github.com>"

ARG DEBIAN_FRONTEND
ARG NPROC
ARG DOCKERUSER
ARG TZ
ARG PYTHON_VERSION
ARG PYTHON_VERSION_SHORT
ARG PYTHON_VERSION_MAJOR
ARG GRPC_CURL_VERSION
ARG MY_INSTALL_DIR
ARG MY_REPOS_DIR

COPY --from=builder /opt/python /opt/python

# Set symbolic link to the alternative Python installation
RUN ln -s "/opt/python/${PYTHON_VERSION}/bin/python${PYTHON_VERSION_MAJOR}" /usr/bin/python

ENV PATH="/opt/python/${PYTHON_VERSION}/bin:${PATH}"
    
WORKDIR "/"

# Install basic dependencies
RUN apt-get update && apt-get install -qq \
    tzdata \
    sudo \
    build-essential \
    cmake \
    autoconf \
    libtool \
    pkg-config \
    checkinstall \
    libssl-dev \
    ca-certificates \
    # TODO: Determine if these need to be installed and remove if not needed
    #libprotobuf-dev \
    #protobuf-compiler \
    zookeeper \
    libzookeeper-mt2 \
    zookeeperd \
    zookeeper-bin \
    libzookeeper-mt-dev \
    python3 \
    python3-pip \
    python3-venv \
    # Add Python dependencies here for compiling from source
    # Network utilities
    iputils-ping \
    dialog \
    openssh-server \
    telnet \
    host \
    net-tools \
    # Other tools
    nano \
    vim \
    git \
    # Installing cmake from source into home directory below
    #cmake \
    curl \
    wget \
    && rm -rf /var/lib/apt/lists/*

# Central Time
RUN ln -fs /usr/share/zoneinfo/$TZ /etc/localtime && dpkg-reconfigure -f noninteractive tzdata
# https://stackoverflow.com/questions/57607381/how-do-i-change-timezone-in-a-docker-container

# Rust
RUN curl --proto '=https' --tlsv1.3 https://sh.rustup.rs -sSf | sh -s -- -y && \
    . "$HOME/.cargo/env" && \
    rustup component add rust-src && \
    echo 'export RUST_SRC_PATH="$(rustc --print sysroot)/lib/rustlib/src/rust/src"' >> ~/.bashrc
ENV RUST_SRC_PATH="$(rustc --print sysroot)/lib/rustlib/src/rust/src"

# grpCurl
RUN wget "https://github.com/fullstorydev/grpcurl/releases/download/v${GRPC_CURL_VERSION}/grpcurl_${GRPC_CURL_VERSION}_linux_x86_64.tar.gz"
RUN tar -xvzf "grpcurl_${GRPC_CURL_VERSION}_linux_x86_64.tar.gz" -C /usr/local/bin
RUN rm -rf "grpcurl_${GRPC_CURL_VERSION}_linux_x86_64.tar.gz"

# Create a new user named '${DOCKERUSER}' and set up a home directory
RUN useradd -m -s /bin/bash ${DOCKERUSER} && \
    echo "${DOCKERUSER}:password" | chpasswd && \
    adduser ${DOCKERUSER} sudo
ENV HOME="/home/${DOCKERUSER}"
ENV USER=${DOCKERUSER}
RUN echo "${DOCKERUSER}:${DOCKERUSER}" | sudo chpasswd
USER ${DOCKERUSER}

# Create custom Python 3.11 environment
# TODO: Figure out how to make this work without dependency on local folder structure
COPY "requirements.txt" "/opt/requirements.txt"
RUN mkdir -p ${HOME}/python/envs
RUN python -m venv "${HOME}/python/envs/py${PYTHON_VERSION_SHORT}" \
    && eval ". ${HOME}/python/envs/py${PYTHON_VERSION_SHORT}/bin/activate" \
    && "${HOME}/python/envs/py${PYTHON_VERSION_SHORT}/bin/python${PYTHON_VERSION_MAJOR}" -m pip install --upgrade pip \
    && pip3 install -r /opt/requirements.txt \
    && deactivate

RUN mkdir -p ${MY_INSTALL_DIR}
RUN mkdir -p ${MY_REPOS_DIR}
RUN mkdir -p "${HOME}/downloads"
RUN mkdir -p "${MY_REPOS_DIR}/grpc"

ENV PATH=${MY_INSTALL_DIR}/bin:${PATH}

WORKDIR "${HOME}/downloads"

# TODO: Move the following into build stage if possible!
# The following is required until we figure out how to tell cmake configuration of aos_pr4 to look for cmake in system library
RUN wget -q -O cmake-linux.sh https://github.com/Kitware/CMake/releases/download/v3.30.3/cmake-3.30.3-linux-x86_64.sh
RUN sh cmake-linux.sh -- --skip-license --prefix="${MY_INSTALL_DIR}"
RUN rm cmake-linux.sh
WORKDIR "${MY_REPOS_DIR}"
# Build gRPC binaries
RUN git clone \
    --recurse-submodules \
    -b v1.66.0 \
    --depth 1 \
    --shallow-submodules \
    https://github.com/grpc/grpc
    
WORKDIR "${MY_REPOS_DIR}/grpc"

RUN mkdir -p cmake/build

WORKDIR "${MY_REPOS_DIR}/grpc/cmake/build"

# Protobuf compiler version doesn't match library version 3.12.4 when installing systemwide
RUN cmake \
    -DgRPC_INSTALL=ON \
    -DgRPC_BUILD_TESTS=OFF \
    # Use Release for production containers
    #-DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_BUILD_TYPE=Debug \
    -DCMAKE_INSTALL_PREFIX=${MY_INSTALL_DIR} \
    ../..
RUN make -j${NPROC}
RUN make install
# checkinstall is an alternative to make install - search Copilot for difference - not currently specified on gRPC QuickStart
#RUN checkinstall -y --pkgname grpc
#RUN ldconfig

# Installing CA cert root cert to trusted store
#COPY ["LOCATION OF CERT", "/usr/local/share/ca-certificates"]
#RUN update-ca-certificates

WORKDIR /home/${DOCKERUSER}/repos
RUN mkdir -p /home/${DOCKERUSER}/repos/aos_pr4

#RUN git clone https://git-codecommit.us-east-2.amazonaws.com/v1/repos/aos_pr4
COPY --chown=${DOCKERUSER}:root "aos_prelab" "/home/${DOCKERUSER}/repos/aos_prelab/"
COPY --chown=${DOCKERUSER}:root "aos_pr3" "/home/${DOCKERUSER}/repos/aos_pr3/"
COPY --chown=${DOCKERUSER}:root "aos_pr4" "/home/${DOCKERUSER}/repos/aos_pr4/"

EXPOSE 50051

#ENTRYPOINT ["/bin/bash"]
ENTRYPOINT ["sh", "-c", "tail -f /dev/null"]
