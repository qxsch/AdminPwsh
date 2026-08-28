FROM mcr.microsoft.com/dotnet/sdk:9.0

ARG TARGETARCH

WORKDIR /app

# install powershell modules
RUN pwsh -Command '& { Install-Module Az -AllowClobber -Force -SkipPublisherCheck -Confirm:$false }' && \
    pwsh -Command '& { Install-Module Microsoft.Graph -AllowClobber -Force -SkipPublisherCheck -Confirm:$false }' && \
    pwsh -Command '& { Install-Module MicrosoftTeams -AllowClobber -Force -SkipPublisherCheck -Confirm:$false }' && \
    pwsh -Command '& { Install-Module ExchangeOnlineManagement -AllowClobber -Force -SkipPublisherCheck -Confirm:$false }' && \
    pwsh -Command '& { Install-Module Microsoft.Online.SharePoint.PowerShell -AllowClobber -Force -SkipPublisherCheck -Confirm:$false }' && \
    pwsh -Command '& { Install-Module PnP.PowerShell -AllowClobber -Force -SkipPublisherCheck -Confirm:$false }'

# install bicep
RUN case "$TARGETARCH" in \
        amd64) bicep_arch="x64" ;; \
        arm64) bicep_arch="arm64" ;; \
        *) echo "Unsupported architecture: $TARGETARCH" >&2; exit 1 ;; \
    esac && \
    curl -Lo /usr/bin/bicep "https://github.com/Azure/bicep/releases/latest/download/bicep-linux-${bicep_arch}" && \
    chmod 755 /usr/bin/bicep

# install Azure CLI
RUN curl -sL https://aka.ms/InstallAzureCLIDeb | bash

# install opentofu
RUN curl --proto "=https" --tlsv1.2 -fsSL https://get.opentofu.org/install-opentofu.sh -o install-opentofu.sh && \
    chmod +x install-opentofu.sh && \
    ./install-opentofu.sh --install-method deb && \
    rm -f install-opentofu.sh

# install local powershell modules (on PSModulePath, so they are auto-imported)
COPY modules/ /usr/local/share/powershell/Modules/


CMD [ "pwsh" ]
