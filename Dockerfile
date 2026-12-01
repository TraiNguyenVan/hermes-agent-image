FROM nousresearch/hermes-agent:stable

RUN apt-get update && apt-get install -y --no-install-recommends \
        adb \
        dbus-x11 \
        fonts-dejavu-core \
        openssh-server \
        tigervnc-standalone-server \
        xfce4-panel \
        xfce4-settings \
        xfce4-terminal \
        xfdesktop4 \
        xfwm4 \
        x11-utils \
        x11-xkb-utils \
        x11-xserver-utils \
        xauth \
    && rm -rf /var/lib/apt/lists/* \
    && passwd -d hermes \
    && mkdir -p /run/sshd /etc/s6-overlay/s6-rc.d/sshd \
    && printf 'longrun\n' > /etc/s6-overlay/s6-rc.d/sshd/type \
    && touch /etc/s6-overlay/s6-rc.d/user/contents.d/sshd
COPY sshd/run /etc/s6-overlay/s6-rc.d/sshd/run
COPY sshd/sshd_config /etc/ssh/hermes_sshd_config
