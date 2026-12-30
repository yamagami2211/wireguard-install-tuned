#!/bin/bash

# セキュア＆チューニング済み WireGuard サーバインストーラー（日本語版）
# ベース: https://github.com/angristan/wireguard-install
# 主な強化点: Debian/Ubuntu で resolvconf を導入しない、IPv6 自動判定・切替、
# MTU 指定（既定 1360）、クライアント PersistentKeepalive 指定（既定 25 秒）、
# IPv4/IPv6 両対応の TCPMSS クランピング、IPv6 PostUp/PostDown ルール補完、
# UFW 対応、任意のカーネルネットワークチューニング（16MB UDP バッファ + FQ + BBR）。

RED='\033[0;31m'
ORANGE='\033[0;33m'
GREEN='\033[0;32m'
NC='\033[0m'

function isRoot() {
	if [ "${EUID}" -ne 0 ]; then
		echo "このスクリプトは root 権限で実行してください"
		exit 1
	fi
}

function checkVirt() {
	if [ "$(systemd-detect-virt)" == "openvz" ]; then
		echo "OpenVZ はサポートされていません"
		exit 1
	fi

	if [ "$(systemd-detect-virt)" == "lxc" ]; then
		echo "LXC は（現時点では）サポートされていません。"
		echo "LXC コンテナ上でも技術的には WireGuard を動かせますが、"
		echo "ホスト側にカーネルモジュールを導入し、コンテナに特定のパラメータを設定した上で"
		echo "コンテナ側にはツールのみをインストールする必要があります。"
		exit 1
	fi
}

function checkOS() {
	source /etc/os-release
	OS="${ID}"
	if [[ ${OS} == "debian" || ${OS} == "raspbian" ]]; then
		if [[ ${VERSION_ID} -lt 10 ]]; then
			echo "ご使用の Debian (${VERSION_ID}) はサポートされていません。Debian 10 Buster 以降を使用してください"
			exit 1
		fi
		OS=debian # raspbian の場合は debian として扱う
	elif [[ ${OS} == "ubuntu" ]]; then
		RELEASE_YEAR=$(echo "${VERSION_ID}" | cut -d'.' -f1)
		if [[ ${RELEASE_YEAR} -lt 18 ]]; then
			echo "ご使用の Ubuntu (${VERSION_ID}) はサポートされていません。Ubuntu 18.04 以降を使用してください"
			exit 1
		fi
	elif [[ ${OS} == "fedora" ]]; then
		if [[ ${VERSION_ID} -lt 32 ]]; then
			echo "ご使用の Fedora (${VERSION_ID}) はサポートされていません。Fedora 32 以降を使用してください"
			exit 1
		fi
	elif [[ ${OS} == 'centos' ]] || [[ ${OS} == 'almalinux' ]] || [[ ${OS} == 'rocky' ]]; then
		if [[ ${VERSION_ID} == 7* ]]; then
			echo "ご使用の CentOS (${VERSION_ID}) はサポートされていません。CentOS 8 以降を使用してください"
			exit 1
		fi
	elif [[ -e /etc/oracle-release ]]; then
		source /etc/os-release
		OS=oracle
	elif [[ -e /etc/arch-release ]]; then
		OS=arch
	else
		echo "Debian、Ubuntu、Fedora、CentOS、AlmaLinux、Oracle Linux、Arch Linux 以外の環境では実行できません"
		exit 1
	fi
}

function getHomeDirForClient() {
	local CLIENT_NAME=$1

	if [ -z "${CLIENT_NAME}" ]; then
		echo "エラー: getHomeDirForClient() にはクライアント名の引数が必要です"
		exit 1
	fi

	# クライアント設定ファイルを出力するホームディレクトリ
	if [ -e "/home/${CLIENT_NAME}" ]; then
		# $1 と同名のユーザーが存在する場合
		HOME_DIR="/home/${CLIENT_NAME}"
	elif [ "${SUDO_USER}" ]; then
		# 存在しない場合は SUDO_USER を使用
		if [ "${SUDO_USER}" == "root" ]; then
			# root として sudo 実行された場合
			HOME_DIR="/root"
		else
			HOME_DIR="/home/${SUDO_USER}"
		fi
	else
		# SUDO_USER が無い場合は /root を使用
		HOME_DIR="/root"
	fi

	echo "$HOME_DIR"
}

function initialCheck() {
	isRoot
	checkVirt
	checkOS
}

function installQuestions() {
	echo "WireGuard インストーラー（チューニング版）へようこそ！"
	echo "ベース: https://github.com/angristan/wireguard-install"
	echo ""
	echo "セットアップを始める前に、いくつか設定項目を確認します。"
	echo "既定値のままで問題なければ、そのまま Enter キーを押してください。"
	echo ""

	# パブリック IPv4 または IPv6 アドレスを自動検出して初期値に設定
	SERVER_PUB_IP=$(ip -4 addr | sed -ne 's|^.* inet \([^/]*\)/.* scope global.*$|\1|p' | awk '{print $1}' | head -1)
	if [[ -z ${SERVER_PUB_IP} ]]; then
		# パブリック IPv6 アドレスを検出
		SERVER_PUB_IP=$(ip -6 addr | sed -ne 's|^.* inet6 \([^/]*\)/.* scope global.*$|\1|p' | head -1)
	fi
	read -rp "公開 IPv4 または IPv6 アドレス: " -e -i "${SERVER_PUB_IP}" SERVER_PUB_IP

	# デフォルトルートから外向きネットワークインタフェースを自動検出して初期値に設定
	SERVER_NIC="$(ip -4 route ls | grep default | grep -Po '(?<=dev )(\S+)' | head -1)"
	until [[ ${SERVER_PUB_NIC} =~ ^[a-zA-Z0-9_.-]+$ ]]; do
		read -rp "外向きネットワークインタフェース名: " -e -i "${SERVER_NIC}" SERVER_PUB_NIC
	done

	until [[ ${SERVER_WG_NIC} =~ ^[a-zA-Z0-9_]+$ && ${#SERVER_WG_NIC} -lt 16 ]]; do
		read -rp "WireGuard インタフェース名: " -e -i wg0 SERVER_WG_NIC
	done

	# IPv4 専用環境での IPv6 ブラックホールを防ぐため IPv6 デフォルトルートを自動判定
	if ip -6 route show default 2>/dev/null | grep -q .; then
		IPV6_SUGGESTION="y"
		echo -e "${GREEN}IPv6 のデフォルトルートを検出しました。${NC}"
	else
		IPV6_SUGGESTION="n"
		echo -e "${ORANGE}IPv6 のデフォルトルートが見つかりません（IPv4 のみ推奨）。${NC}"
	fi
	until [[ ${ENABLE_IPV6} =~ ^[yYnN]$ ]]; do
		read -rp "IPv6 サポートを有効にしますか? [y/n]: " -e -i "${IPV6_SUGGESTION}" ENABLE_IPV6
	done
	ENABLE_IPV6="${ENABLE_IPV6,,}"

	until [[ ${SERVER_WG_IPV4} =~ ^([0-9]{1,3}\.){3} ]]; do
		read -rp "サーバの WireGuard IPv4 アドレス: " -e -i 10.66.66.1 SERVER_WG_IPV4
	done

	if [[ ${ENABLE_IPV6} == 'y' ]]; then
		until [[ ${SERVER_WG_IPV6} =~ ^([a-f0-9]{1,4}:){3,4}: ]]; do
			read -rp "サーバの WireGuard IPv6 アドレス: " -e -i fd42:42:42::1 SERVER_WG_IPV6
		done
	else
		SERVER_WG_IPV6=""
	fi

	# プライベートポート範囲からランダムなポート番号を生成
	RANDOM_PORT=$(shuf -i49152-65535 -n1)
	until [[ ${SERVER_PORT} =~ ^[0-9]+$ ]] && [ "${SERVER_PORT}" -ge 1 ] && [ "${SERVER_PORT}" -le 65535 ]; do
		read -rp "WireGuard の待ち受けポート [1-65535]: " -e -i "${RANDOM_PORT}" SERVER_PORT
	done

	until [[ ${SERVER_WG_MTU} =~ ^[0-9]+$ ]] && [ "${SERVER_WG_MTU}" -ge 1280 ] && [ "${SERVER_WG_MTU}" -le 1440 ]; do
		read -rp "WireGuard の MTU [1280-1440]: " -e -i 1360 SERVER_WG_MTU
	done

	until [[ ${CLIENT_KEEPALIVE} =~ ^[0-9]+$ ]] && [ "${CLIENT_KEEPALIVE}" -ge 0 ] && [ "${CLIENT_KEEPALIVE}" -le 65535 ]; do
		read -rp "クライアントの PersistentKeepalive（秒、0 で無効）: " -e -i 25 CLIENT_KEEPALIVE
	done

	# 既定 DNS は Cloudflare
	until [[ ${CLIENT_DNS_1} =~ ^((25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\.){3}(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)$ ]]; do
		read -rp "クライアント用プライマリ DNS: " -e -i 1.1.1.1 CLIENT_DNS_1
	done
	until [[ ${CLIENT_DNS_2} =~ ^((25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)\.){3}(25[0-5]|2[0-4][0-9]|[01]?[0-9][0-9]?)$ ]]; do
		read -rp "クライアント用セカンダリ DNS（任意）: " -e -i 1.0.0.1 CLIENT_DNS_2
		if [[ ${CLIENT_DNS_2} == "" ]]; then
			CLIENT_DNS_2="${CLIENT_DNS_1}"
		fi
	done

	if [[ ${ENABLE_IPV6} == 'y' ]]; then
		DEFAULT_ALLOWED_IPS="0.0.0.0/0,::/0"
	else
		DEFAULT_ALLOWED_IPS="0.0.0.0/0"
	fi
	until [[ ${ALLOWED_IPS} =~ ^.+$ ]]; do
		echo -e "\nWireGuard では AllowedIPs で VPN 経由にする通信範囲を指定します。"
		read -rp "生成するクライアントの AllowedIPs（全通信を通す場合は既定値のまま）: " -e -i "${DEFAULT_ALLOWED_IPS}" ALLOWED_IPS
		if [[ ${ALLOWED_IPS} == "" ]]; then
			ALLOWED_IPS="${DEFAULT_ALLOWED_IPS}"
		fi
	done

	until [[ ${ENABLE_TUNING} =~ ^[yYnN]$ ]]; do
		read -rp "カーネルネットワークチューニング（16MB UDP バッファ + FQ + BBR）を適用しますか? [y/n]: " -e -i y ENABLE_TUNING
	done
	ENABLE_TUNING="${ENABLE_TUNING,,}"

	echo ""
	echo "設定の確認が完了しました。これから WireGuard サーバをセットアップします。"
	echo "インストールの最後に最初のクライアント設定を作成できます。"
	read -n1 -r -p "続行するには何かキーを押してください..."
}

function installWireGuard() {
	# 先に設定項目を質問
	installQuestions

	# WireGuard ツールとモジュールを導入（システムの DNS 設定を保護するため Debian/Ubuntu では resolvconf を入れない）
	if [[ ${OS} == 'ubuntu' ]] || [[ ${OS} == 'debian' && ${VERSION_ID} -gt 10 ]]; then
		apt-get update
		apt-get install -y wireguard iptables qrencode
	elif [[ ${OS} == 'debian' ]]; then
		if ! grep -rqs "^deb .* buster-backports" /etc/apt/; then
			echo "deb http://deb.debian.org/debian buster-backports main" >/etc/apt/sources.list.d/backports.list
			apt-get update
		fi
		apt update
		apt-get install -y iptables qrencode
		apt-get install -y -t buster-backports wireguard
	elif [[ ${OS} == 'fedora' ]]; then
		if [[ ${VERSION_ID} -lt 32 ]]; then
			dnf install -y dnf-plugins-core
			dnf copr enable -y jdoss/wireguard
			dnf install -y wireguard-dkms
		fi
		dnf install -y wireguard-tools iptables qrencode
	elif [[ ${OS} == 'centos' ]] || [[ ${OS} == 'almalinux' ]] || [[ ${OS} == 'rocky' ]]; then
		if [[ ${VERSION_ID} == 8* ]]; then
			yum install -y epel-release elrepo-release
			yum install -y kmod-wireguard
			yum install -y qrencode # release 9 では利用不可
		fi
		yum install -y wireguard-tools iptables
	elif [[ ${OS} == 'oracle' ]]; then
		dnf install -y oraclelinux-developer-release-el8
		dnf config-manager --disable -y ol8_developer
		dnf config-manager --enable -y ol8_developer_UEKR6
		dnf config-manager --save -y --setopt=ol8_developer_UEKR6.includepkgs='wireguard-tools*'
		dnf install -y wireguard-tools qrencode iptables
	elif [[ ${OS} == 'arch' ]]; then
		pacman -S --needed --noconfirm wireguard-tools qrencode
	fi

	# /etc/wireguard ディレクトリの存在を確保（Fedora 等で未作成の場合がある）
	mkdir -p /etc/wireguard >/dev/null 2>&1

	chmod 600 -R /etc/wireguard/

	SERVER_PRIV_KEY=$(wg genkey)
	SERVER_PUB_KEY=$(echo "${SERVER_PRIV_KEY}" | wg pubkey)

	# WireGuard 設定パラメータを保存
	echo "SERVER_PUB_IP=${SERVER_PUB_IP}
SERVER_PUB_NIC=${SERVER_PUB_NIC}
SERVER_WG_NIC=${SERVER_WG_NIC}
ENABLE_IPV6=${ENABLE_IPV6}
SERVER_WG_IPV4=${SERVER_WG_IPV4}
SERVER_WG_IPV6=${SERVER_WG_IPV6}
SERVER_PORT=${SERVER_PORT}
SERVER_WG_MTU=${SERVER_WG_MTU}
CLIENT_KEEPALIVE=${CLIENT_KEEPALIVE}
ENABLE_TUNING=${ENABLE_TUNING}
SERVER_PRIV_KEY=${SERVER_PRIV_KEY}
SERVER_PUB_KEY=${SERVER_PUB_KEY}
CLIENT_DNS_1=${CLIENT_DNS_1}
CLIENT_DNS_2=${CLIENT_DNS_2}
ALLOWED_IPS=${ALLOWED_IPS}" >/etc/wireguard/params

	if [[ ${ENABLE_IPV6} == 'y' ]]; then
		SERVER_ADDR="${SERVER_WG_IPV4}/24,${SERVER_WG_IPV6}/64"
	else
		SERVER_ADDR="${SERVER_WG_IPV4}/24"
	fi

	# サーバインタフェース設定を作成
	echo "[Interface]
Address = ${SERVER_ADDR}
ListenPort = ${SERVER_PORT}
MTU = ${SERVER_WG_MTU}
PrivateKey = ${SERVER_PRIV_KEY}" >"/etc/wireguard/${SERVER_WG_NIC}.conf"

	if pgrep firewalld >/dev/null 2>&1; then
		FIREWALLD_IPV4_ADDRESS=$(echo "${SERVER_WG_IPV4}" | cut -d"." -f1-3)".0"
		if [[ ${ENABLE_IPV6} == 'y' ]]; then
			FIREWALLD_IPV6_ADDRESS=$(echo "${SERVER_WG_IPV6}" | sed 's/:[^:]*$/:0/')
			echo "PostUp = firewall-cmd --add-port ${SERVER_PORT}/udp && firewall-cmd --add-rich-rule='rule family=ipv4 source address=${FIREWALLD_IPV4_ADDRESS}/24 masquerade' && firewall-cmd --add-rich-rule='rule family=ipv6 source address=${FIREWALLD_IPV6_ADDRESS}/64 masquerade'
PostDown = firewall-cmd --remove-port ${SERVER_PORT}/udp && firewall-cmd --remove-rich-rule='rule family=ipv4 source address=${FIREWALLD_IPV4_ADDRESS}/24 masquerade' && firewall-cmd --remove-rich-rule='rule family=ipv6 source address=${FIREWALLD_IPV6_ADDRESS}/64 masquerade'" >>"/etc/wireguard/${SERVER_WG_NIC}.conf"
		else
			echo "PostUp = firewall-cmd --add-port ${SERVER_PORT}/udp && firewall-cmd --add-rich-rule='rule family=ipv4 source address=${FIREWALLD_IPV4_ADDRESS}/24 masquerade'
PostDown = firewall-cmd --remove-port ${SERVER_PORT}/udp && firewall-cmd --remove-rich-rule='rule family=ipv4 source address=${FIREWALLD_IPV4_ADDRESS}/24 masquerade'" >>"/etc/wireguard/${SERVER_WG_NIC}.conf"
		fi
	else
		echo "PostUp = iptables -I INPUT -p udp --dport ${SERVER_PORT} -j ACCEPT
PostUp = iptables -I FORWARD -i ${SERVER_PUB_NIC} -o ${SERVER_WG_NIC} -j ACCEPT
PostUp = iptables -I FORWARD -i ${SERVER_WG_NIC} -j ACCEPT
PostUp = iptables -t nat -A POSTROUTING -o ${SERVER_PUB_NIC} -j MASQUERADE
PostUp = iptables -t mangle -A FORWARD -i ${SERVER_WG_NIC} -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
PostUp = iptables -t mangle -A FORWARD -o ${SERVER_WG_NIC} -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu" >>"/etc/wireguard/${SERVER_WG_NIC}.conf"

		if [[ ${ENABLE_IPV6} == 'y' ]]; then
			echo "PostUp = ip6tables -I INPUT -p udp --dport ${SERVER_PORT} -j ACCEPT
PostUp = ip6tables -I FORWARD -i ${SERVER_PUB_NIC} -o ${SERVER_WG_NIC} -j ACCEPT
PostUp = ip6tables -I FORWARD -i ${SERVER_WG_NIC} -j ACCEPT
PostUp = ip6tables -t nat -A POSTROUTING -o ${SERVER_PUB_NIC} -j MASQUERADE
PostUp = ip6tables -t mangle -A FORWARD -i ${SERVER_WG_NIC} -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
PostUp = ip6tables -t mangle -A FORWARD -o ${SERVER_WG_NIC} -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu" >>"/etc/wireguard/${SERVER_WG_NIC}.conf"
		fi

		echo "PostDown = iptables -D INPUT -p udp --dport ${SERVER_PORT} -j ACCEPT
PostDown = iptables -D FORWARD -i ${SERVER_PUB_NIC} -o ${SERVER_WG_NIC} -j ACCEPT
PostDown = iptables -D FORWARD -i ${SERVER_WG_NIC} -j ACCEPT
PostDown = iptables -t nat -D POSTROUTING -o ${SERVER_PUB_NIC} -j MASQUERADE
PostDown = iptables -t mangle -D FORWARD -i ${SERVER_WG_NIC} -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
PostDown = iptables -t mangle -D FORWARD -o ${SERVER_WG_NIC} -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu" >>"/etc/wireguard/${SERVER_WG_NIC}.conf"

		if [[ ${ENABLE_IPV6} == 'y' ]]; then
			echo "PostDown = ip6tables -D INPUT -p udp --dport ${SERVER_PORT} -j ACCEPT
PostDown = ip6tables -D FORWARD -i ${SERVER_PUB_NIC} -o ${SERVER_WG_NIC} -j ACCEPT
PostDown = ip6tables -D FORWARD -i ${SERVER_WG_NIC} -j ACCEPT
PostDown = ip6tables -t nat -D POSTROUTING -o ${SERVER_PUB_NIC} -j MASQUERADE
PostDown = ip6tables -t mangle -D FORWARD -i ${SERVER_WG_NIC} -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
PostDown = ip6tables -t mangle -D FORWARD -o ${SERVER_WG_NIC} -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu" >>"/etc/wireguard/${SERVER_WG_NIC}.conf"
		fi
	fi

	# UFW が有効な場合は WireGuard の待ち受けポートを許可
	if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
		ufw allow "${SERVER_PORT}/udp"
	fi

	# サーバのパケット転送を有効化
	echo "net.ipv4.ip_forward = 1" >/etc/sysctl.d/wg.conf
	if [[ ${ENABLE_IPV6} == 'y' ]]; then
		echo "net.ipv6.conf.all.forwarding = 1" >>/etc/sysctl.d/wg.conf
	fi

	# 任意のカーネルネットワークチューニング（16MB UDP バッファ + FQ + BBR）
	if [[ ${ENABLE_TUNING} == 'y' ]]; then
		modprobe tcp_bbr 2>/dev/null || true
		cat <<'EOF' >/etc/sysctl.d/99-wg-tuning.conf
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.core.rmem_default = 1048576
net.core.wmem_default = 1048576
net.core.netdev_max_backlog = 5000
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
	fi

	sysctl --system

	systemctl start "wg-quick@${SERVER_WG_NIC}"
	systemctl enable "wg-quick@${SERVER_WG_NIC}"

	newClient
	echo -e "${GREEN}クライアントを追加したい場合は、このスクリプトをもう一度実行してください。${NC}"

	# WireGuard が稼働中か確認
	systemctl is-active --quiet "wg-quick@${SERVER_WG_NIC}"
	WG_RUNNING=$?

	# カーネル更新直後は WireGuard が起動しない場合があるため再起動を案内
	if [[ ${WG_RUNNING} -ne 0 ]]; then
		echo -e "\n${RED}警告: WireGuard が起動していないようです。${NC}"
		echo -e "${ORANGE}次のコマンドで状態を確認できます: systemctl status wg-quick@${SERVER_WG_NIC}${NC}"
		echo -e "${ORANGE}\"Cannot find device ${SERVER_WG_NIC}\" のようなエラーが出る場合は、サーバを再起動してください。${NC}"
	else # WireGuard 稼働中
		echo -e "\n${GREEN}WireGuard は正常に稼働しています。${NC}"
		echo -e "${GREEN}次のコマンドで状態を確認できます: systemctl status wg-quick@${SERVER_WG_NIC}\n\n${NC}"
		echo -e "${ORANGE}クライアントからインターネットに接続できない場合は、サーバを再起動してみてください。${NC}"
	fi
}

function newClient() {
	# SERVER_PUB_IP が IPv6 で角括弧がない場合は付与
	if [[ ${SERVER_PUB_IP} =~ .*:.* ]]; then
		if [[ ${SERVER_PUB_IP} != *"["* ]] || [[ ${SERVER_PUB_IP} != *"]"* ]]; then
			SERVER_PUB_IP="[${SERVER_PUB_IP}]"
		fi
	fi
	ENDPOINT="${SERVER_PUB_IP}:${SERVER_PORT}"

	echo ""
	echo "クライアント設定の作成"
	echo ""
	echo "クライアント名は半角英数字・アンダースコア・ハイフンのみ使用でき、15 文字以内にしてください。"

	CLIENT_EXISTS=1
	until [[ ${CLIENT_NAME} =~ ^[a-zA-Z0-9_-]+$ && ${CLIENT_EXISTS} == '0' && ${#CLIENT_NAME} -lt 16 ]]; do
		read -rp "クライアント名: " -e CLIENT_NAME
		CLIENT_EXISTS=$(grep -c -E "^### Client ${CLIENT_NAME}\$" "/etc/wireguard/${SERVER_WG_NIC}.conf")

		if [[ ${CLIENT_EXISTS} != 0 ]]; then
			echo ""
			echo -e "${ORANGE}同じ名前のクライアントがすでに登録されています。別の名前を入力してください。${NC}"
			echo ""
		fi
	done

	BASE_IP=$(echo "$SERVER_WG_IPV4" | awk -F '.' '{ print $1"."$2"."$3 }')
	for DOT_IP in {2..254}; do
		DOT_EXISTS=$(grep -c -F "${BASE_IP}.${DOT_IP}/32" "/etc/wireguard/${SERVER_WG_NIC}.conf")
		if [[ ${DOT_EXISTS} == '0' ]]; then
			break
		fi
	done

	if [[ ${DOT_EXISTS} != '0' ]]; then
		echo ""
		echo "現在のサブネットでは最大 253 台までしかクライアントを作成できません。"
		exit 1
	fi

	IPV4_EXISTS=1
	until [[ ${IPV4_EXISTS} == '0' ]]; do
		read -rp "クライアントの WireGuard IPv4: ${BASE_IP}." -e -i "${DOT_IP}" DOT_IP
		CLIENT_WG_IPV4="${BASE_IP}.${DOT_IP}"
		IPV4_EXISTS=$(grep -c -F "${CLIENT_WG_IPV4}/32" "/etc/wireguard/${SERVER_WG_NIC}.conf")

		if [[ ${IPV4_EXISTS} != 0 ]]; then
			echo ""
			echo -e "${ORANGE}指定された IPv4 アドレスはすでに使用されています。別の値を入力してください。${NC}"
			echo ""
		fi
	done

	if [[ ${ENABLE_IPV6} == 'y' ]]; then
		BASE_IP_V6=$(echo "$SERVER_WG_IPV6" | awk -F '::' '{ print $1 }')
		DOT_IP_V6="${DOT_IP}"
		IPV6_EXISTS=1
		until [[ ${IPV6_EXISTS} == '0' ]]; do
			read -rp "クライアントの WireGuard IPv6: ${BASE_IP_V6}::" -e -i "${DOT_IP_V6}" DOT_IP_V6
			CLIENT_WG_IPV6="${BASE_IP_V6}::${DOT_IP_V6}"
			IPV6_EXISTS=$(grep -c -F "${CLIENT_WG_IPV6}/128" "/etc/wireguard/${SERVER_WG_NIC}.conf")

			if [[ ${IPV6_EXISTS} != 0 ]]; then
				echo ""
				echo -e "${ORANGE}指定された IPv6 アドレスはすでに使用されています。別の値を入力してください。${NC}"
				echo ""
			fi
		done
		CLIENT_ADDR="${CLIENT_WG_IPV4}/32,${CLIENT_WG_IPV6}/128"
		PEER_ALLOWED_IPS="${CLIENT_WG_IPV4}/32,${CLIENT_WG_IPV6}/128"
	else
		CLIENT_ADDR="${CLIENT_WG_IPV4}/32"
		PEER_ALLOWED_IPS="${CLIENT_WG_IPV4}/32"
	fi

	# クライアント用の鍵ペアと事前共有鍵を生成
	CLIENT_PRIV_KEY=$(wg genkey)
	CLIENT_PUB_KEY=$(echo "${CLIENT_PRIV_KEY}" | wg pubkey)
	CLIENT_PRE_SHARED_KEY=$(wg genpsk)

	HOME_DIR=$(getHomeDirForClient "${CLIENT_NAME}")
	CLIENT_CONF_FILE="${HOME_DIR}/${SERVER_WG_NIC}-client-${CLIENT_NAME}.conf"

	# クライアント設定ファイルを作成
	echo "[Interface]
PrivateKey = ${CLIENT_PRIV_KEY}
Address = ${CLIENT_ADDR}
DNS = ${CLIENT_DNS_1},${CLIENT_DNS_2}
MTU = ${SERVER_WG_MTU}

[Peer]
PublicKey = ${SERVER_PUB_KEY}
PresharedKey = ${CLIENT_PRE_SHARED_KEY}
Endpoint = ${ENDPOINT}
AllowedIPs = ${ALLOWED_IPS}" >"${CLIENT_CONF_FILE}"

	if [[ ${CLIENT_KEEPALIVE} -gt 0 ]]; then
		echo "PersistentKeepalive = ${CLIENT_KEEPALIVE}" >>"${CLIENT_CONF_FILE}"
	fi

	# サーバ設定にピアとして追記（.en.sh と互換性を保つためマーカーは英語のまま維持）
	echo -e "\n### Client ${CLIENT_NAME}
[Peer]
PublicKey = ${CLIENT_PUB_KEY}
PresharedKey = ${CLIENT_PRE_SHARED_KEY}
AllowedIPs = ${PEER_ALLOWED_IPS}" >>"/etc/wireguard/${SERVER_WG_NIC}.conf"

	wg syncconf "${SERVER_WG_NIC}" <(wg-quick strip "${SERVER_WG_NIC}")

	# qrencode があれば QR コードを表示
	if command -v qrencode &>/dev/null; then
		echo -e "${GREEN}\nクライアント設定の QR コード:\n${NC}"
		qrencode -t ansiutf8 -l L <"${CLIENT_CONF_FILE}"
		echo ""
	fi

	echo -e "${GREEN}クライアント設定ファイルの保存先: ${CLIENT_CONF_FILE}${NC}"
}

function listClients() {
	NUMBER_OF_CLIENTS=$(grep -c -E "^### Client" "/etc/wireguard/${SERVER_WG_NIC}.conf")
	if [[ ${NUMBER_OF_CLIENTS} -eq 0 ]]; then
		echo ""
		echo "登録されているクライアントはありません。"
		exit 1
	fi

	grep -E "^### Client" "/etc/wireguard/${SERVER_WG_NIC}.conf" | cut -d ' ' -f 3 | nl -s ') '
}

function revokeClient() {
	NUMBER_OF_CLIENTS=$(grep -c -E "^### Client" "/etc/wireguard/${SERVER_WG_NIC}.conf")
	if [[ ${NUMBER_OF_CLIENTS} == '0' ]]; then
		echo ""
		echo "登録されているクライアントはありません。"
		exit 1
	fi

	echo ""
	echo "削除（無効化）するクライアントを選択してください"
	grep -E "^### Client" "/etc/wireguard/${SERVER_WG_NIC}.conf" | cut -d ' ' -f 3 | nl -s ') '
	until [[ ${CLIENT_NUMBER} -ge 1 && ${CLIENT_NUMBER} -le ${NUMBER_OF_CLIENTS} ]]; do
		if [[ ${CLIENT_NUMBER} == '1' ]]; then
			read -rp "クライアントを選択 [1]: " CLIENT_NUMBER
		else
			read -rp "クライアントを選択 [1-${NUMBER_OF_CLIENTS}]: " CLIENT_NUMBER
		fi
	done

	# 選択番号に対応するクライアント名を取得
	CLIENT_NAME=$(grep -E "^### Client" "/etc/wireguard/${SERVER_WG_NIC}.conf" | cut -d ' ' -f 3 | sed -n "${CLIENT_NUMBER}"p)

	# $CLIENT_NAME に一致する [Peer] ブロックを削除
	sed -i "/^### Client ${CLIENT_NAME}\$/,/^$/d" "/etc/wireguard/${SERVER_WG_NIC}.conf"

	# 生成済みのクライアント設定ファイルを削除
	HOME_DIR=$(getHomeDirForClient "${CLIENT_NAME}")
	rm -f "${HOME_DIR}/${SERVER_WG_NIC}-client-${CLIENT_NAME}.conf"

	# 変更を WireGuard へ反映
	wg syncconf "${SERVER_WG_NIC}" <(wg-quick strip "${SERVER_WG_NIC}")
}

function uninstallWg() {
	echo ""
	echo -e "\n${RED}警告: WireGuard をアンインストールし、すべての設定ファイルを削除します！${NC}"
	echo -e "${ORANGE}設定を保管したい場合は、事前に /etc/wireguard ディレクトリをバックアップしてください。\n${NC}"
	read -rp "本当に WireGuard を削除しますか? [y/n]: " -e REMOVE
	REMOVE=${REMOVE:-n}
	if [[ $REMOVE == 'y' ]]; then
		checkOS

		systemctl stop "wg-quick@${SERVER_WG_NIC}"
		systemctl disable "wg-quick@${SERVER_WG_NIC}"

		if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
			ufw delete allow "${SERVER_PORT}/udp" >/dev/null 2>&1 || true
		fi

		if [[ ${OS} == 'ubuntu' ]]; then
			apt-get remove -y wireguard wireguard-tools qrencode
		elif [[ ${OS} == 'debian' ]]; then
			apt-get remove -y wireguard wireguard-tools qrencode
		elif [[ ${OS} == 'fedora' ]]; then
			dnf remove -y --noautoremove wireguard-tools qrencode
			if [[ ${VERSION_ID} -lt 32 ]]; then
				dnf remove -y --noautoremove wireguard-dkms
				dnf copr disable -y jdoss/wireguard
			fi
		elif [[ ${OS} == 'centos' ]] || [[ ${OS} == 'almalinux' ]] || [[ ${OS} == 'rocky' ]]; then
			yum remove -y --noautoremove wireguard-tools
			if [[ ${VERSION_ID} == 8* ]]; then
				yum remove --noautoremove kmod-wireguard qrencode
			fi
		elif [[ ${OS} == 'oracle' ]]; then
			yum remove --noautoremove wireguard-tools qrencode
		elif [[ ${OS} == 'arch' ]]; then
			pacman -Rs --noconfirm wireguard-tools qrencode
		fi

		rm -rf /etc/wireguard
		rm -f /etc/sysctl.d/wg.conf
		rm -f /etc/sysctl.d/99-wg-tuning.conf

		# sysctl を再読み込み
		sysctl --system

		# WireGuard が停止したか確認
		systemctl is-active --quiet "wg-quick@${SERVER_WG_NIC}"
		WG_RUNNING=$?

		if [[ ${WG_RUNNING} -eq 0 ]]; then
			echo "WireGuard のアンインストールに失敗しました。"
			exit 1
		else
			echo "WireGuard のアンインストールが完了しました。"
			exit 0
		fi
	else
		echo ""
		echo "削除を中止しました。"
	fi
}

function manageMenu() {
	echo "WireGuard インストーラー（チューニング版）へようこそ！"
	echo "ベース: https://github.com/angristan/wireguard-install"
	echo ""
	echo "WireGuard はすでにインストールされています。"
	echo ""
	echo "実行する操作を選択してください:"
	echo "   1) クライアントを追加"
	echo "   2) クライアント一覧を表示"
	echo "   3) クライアントを削除（無効化）"
	echo "   4) WireGuard をアンインストール"
	echo "   5) 終了"
	until [[ ${MENU_OPTION} =~ ^[1-5]$ ]]; do
		read -rp "操作を選択 [1-5]: " MENU_OPTION
	done
	case "${MENU_OPTION}" in
	1)
		newClient
		;;
	2)
		listClients
		;;
	3)
		revokeClient
		;;
	4)
		uninstallWg
		;;
	5)
		exit 0
		;;
	esac
}

# root 権限・仮想化環境・OS を確認
initialCheck

# すでにインストール済みの場合はパラメータを読み込んで管理メニューを表示
if [[ -e /etc/wireguard/params ]]; then
	source /etc/wireguard/params
	# 元のスクリプトで生成された params との後方互換デフォルト値
	ENABLE_IPV6="${ENABLE_IPV6:-y}"
	SERVER_WG_MTU="${SERVER_WG_MTU:-1360}"
	CLIENT_KEEPALIVE="${CLIENT_KEEPALIVE:-25}"
	ENABLE_TUNING="${ENABLE_TUNING:-n}"
	manageMenu
else
	installWireGuard
fi
