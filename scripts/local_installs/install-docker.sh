#!/bin/sh

brew install docker
brew install docker-cli
mkdir -p ~/.docker
touch ~/.docker/daemon.json
echo '{
    "hosts": ["unix:///var/run/docker.sock", "tcp://0.0.0.0:2375"]
}' > ~/.docker/daemon.json
brew services start docker
docker --version
brew install docker-compose
brew install docker-buildx
sudo port install docker-buildx-plugin
echo '{
     "experimental": "enabled"
   }' > ~/.docker/daemon.json
#docker buildx create --name mybuilder --driver docker-container --use
#docker buildx inspect mybuilder --bootstrap