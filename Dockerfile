FROM debian:bookworm

# Add non-free and contrib repositories, including updates and security patches
RUN rm -f /etc/apt/sources.list.d/debian.sources \
    && echo "deb http://deb.debian.org/debian bookworm main contrib non-free non-free-firmware" > /etc/apt/sources.list \
    && echo "deb http://deb.debian.org/debian-security bookworm-security main contrib non-free non-free-firmware" >> /etc/apt/sources.list \
    && echo "deb http://deb.debian.org/debian bookworm-updates main contrib non-free non-free-firmware" >> /etc/apt/sources.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        unrar \
        unzip \
        7zip \
        tar \
        gzip \
        bzip2 \
        xz-utils \
        zstd \
        lz4 \
        lzip \
    && rm -rf /var/lib/apt/lists/*

# Copy the script to the container
COPY extract.sh /extract.sh

# Ensure the script is executable
RUN chmod +x /extract.sh

# Run the extraction script directly as PID 1 so SIGTERM/SIGINT are handled cleanly
CMD ["/extract.sh"]
