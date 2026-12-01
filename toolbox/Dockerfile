# syntax=docker/dockerfile:1
# Imagen "toolbox" del lab: trae kubectl, helm, kind, trivy y el cliente docker.
# El host solo necesita Docker; todo lo demás corre acá adentro (ver lab.sh / lab.ps1).
# Versiones verificadas el 2026-11-30.

FROM docker:28.5.1-cli   AS docker-cli
FROM alpine/helm:3.19.0  AS helm
FROM aquasec/trivy:0.74.0 AS trivy

FROM debian:bookworm-slim
ARG TARGETARCH
ARG KUBECTL_VERSION=v1.35.8
ARG KIND_VERSION=v0.33.0

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl bash-completion jq less procps \
 && rm -rf /var/lib/apt/lists/*

RUN curl -fsSLo /usr/local/bin/kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl" \
 && curl -fsSLo /usr/local/bin/kind "https://kind.sigs.k8s.io/dl/${KIND_VERSION}/kind-linux-${TARGETARCH}" \
 && chmod +x /usr/local/bin/kubectl /usr/local/bin/kind

COPY --from=docker-cli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=helm       /usr/bin/helm         /usr/local/bin/helm
COPY --from=trivy      /usr/local/bin/trivy  /usr/local/bin/trivy

# Alias "k" y autocompletado para cualquier shell interactiva (lab shell).
RUN { \
      echo 'source /usr/share/bash-completion/bash_completion'; \
      echo 'source <(kubectl completion bash)'; \
      echo 'source <(helm completion bash)'; \
      echo "alias k=kubectl"; \
      echo 'complete -o default -F __start_kubectl k'; \
      echo "PS1='\[\e[1;35m\](lab-k8s)\[\e[0m\] \w \$ '"; \
    } >> /etc/bash.bashrc

WORKDIR /lab
CMD ["bash"]
