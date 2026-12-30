# wireguard-install-tuned

[English](README.md) | 日本語

[angristan/wireguard-install](https://github.com/angristan/wireguard-install) をベースに、実用上の安定性・安全性・スループットを強化した Linux 向け WireGuard VPN サーバインストーラーです。

本家のシンプルな対話型セットアップと管理メニューをそのまま維持しつつ、IPv6 自動判定・MTU / TCPMSS 最適化・モバイル回線向け Keepalive・UFW 対応・任意のカーネルネットワークチューニング（16MB UDP バッファ + FQ + BBR）などを組み込んでいます。

## 同梱スクリプト

| ファイル名 | 言語 | 説明 |
| :--- | :--- | :--- |
| `wireguard-install-tuned.en.sh` | 英語 | 英語版の対話型インストーラー・管理スクリプト |
| `wireguard-install-tuned.ja.sh` | 日本語 | 日本語版の対話型インストーラー・管理スクリプト |

どちらのスクリプトも同じ `/etc/wireguard/params` と `### Client <name>` マーカーを使用するため、同一サーバ上で `.ja.sh` と `.en.sh` を混在して運用できます。

## 本家 `angristan/wireguard-install` からの主な補完・修正点

- **Debian / Ubuntu で `resolvconf` をインストールしない**
  - `wireguard iptables qrencode` のみを導入し、`/etc/resolv.conf` や `systemd-resolved` の設定が意図せず書き換わるのを防ぎます（Debian 12/13 や Ubuntu 環境向け）。
- **IPv6 の自動判定と有効 / 無効の切り替え（`ENABLE_IPV6`）**
  - IPv6 デフォルトルート（`ip -6 route show default`）の有無から既定値（`y` / `n`）を自動判定します。
  - 無効（`n`）にした場合は、サーバ・クライアントの IPv6 アドレス、クライアント `AllowedIPs` の `::/0`、`ip6tables` ルール、`net.ipv6.conf.all.forwarding` をすべて省略し、IPv4 専用環境での IPv6 ブラックホールを防ぎます。
- **MTU の指定に対応（`SERVER_WG_MTU`、既定値 `1360`、範囲 `1280`〜`1440`）**
  - サーバ設定（`/etc/wireguard/<wg_nic>.conf`）と生成される全クライアント設定（`.conf`）の `[Interface]` に `MTU = <値>` を自動で書き込み、PPPoE・IPoE（MAP-E / DS-Lite）・4G/5G モバイル回線でのパケット断片化を防ぎます。
- **クライアント `PersistentKeepalive` の指定に対応（`CLIENT_KEEPALIVE`、既定値 `25` 秒、`0` で無効）**
  - `0` より大きい値を指定した場合、クライアント設定の `[Peer]` に `PersistentKeepalive = <値>` を自動追記し、無通信時の NAT / CGNAT タイムアウト切断を防ぎます。
- **IPv4 / IPv6 `PostUp`・`PostDown` ルール補完、TCPMSS クランピング、UFW 対応**
  - IPv4 および（有効時の）IPv6 の送受信両方向に `TCPMSS --clamp-mss-to-pmtu` を追加します。
  - 本家で抜けていた IPv6 の `INPUT`（VPN ポート許可）と戻り方向の `FORWARD`（`-i <pub_nic> -o <wg_nic>`）ルールを補完しています。
  - `firewalld` 環境の IPv6 プレフィックス誤り（`/24` → `/64`）を修正し、`ENABLE_IPV6` に応じてルールを切り替えます。
  - `ufw` が有効な環境では、インストール時に `ufw allow <port>/udp`、アンインストール時に該当ルールの削除を自動実行します。
- **任意のカーネルネットワークチューニング（`/etc/sysctl.d/99-wg-tuning.conf`、既定値 `y`）**
  - `tcp_bbr` モジュールのロードを試みたうえで、以下を適用します。
    ```ini
    net.core.rmem_max = 16777216
    net.core.wmem_max = 16777216
    net.core.rmem_default = 1048576
    net.core.wmem_default = 1048576
    net.core.netdev_max_backlog = 5000
    net.core.default_qdisc = fq
    net.ipv4.tcp_congestion_control = bbr
    ```
  - アンインストール時にこのファイルも自動削除されます。
- **その他の信頼性向上・不具合修正**
  - 外向きインタフェース名の正規表現でハイフン（`-`）とドット（`.`）を許容（VLAN インタフェース等に対応）。
  - `newClient()` の空き IP 判定を `/32` 完全一致（`grep -c -F`）に修正し、IPv4 / IPv6 のホスト部変数を分離。
  - 本家スクリプトで生成された既存の `/etc/wireguard/params` を読み込んだ場合の後方互換デフォルト値（`ENABLE_IPV6=y`, `SERVER_WG_MTU=1360`, `CLIENT_KEEPALIVE=25`, `ENABLE_TUNING=n`）を設定。

## 動作要件

対応 Linux ディストリビューション（スクリプト内の `checkOS()` 基準）:

- **Debian** 10 以降（Debian 12 Bookworm、Debian 13 Trixie を含む） / **Raspbian** 10 以降
- **Ubuntu** 18.04 以降
- **Fedora** 32 以降
- **CentOS** / **AlmaLinux** / **Rocky Linux** 8 以降
- **Oracle Linux**
- **Arch Linux**

その他の要件:

- **root 権限**（`sudo` または `root` ユーザー）
- **OpenVZ** および **LXC** は**非対応**です

## 使い方

### インストール

日本語版を使う場合:

```bash
chmod +x wireguard-install-tuned.ja.sh
sudo ./wireguard-install-tuned.ja.sh
```

英語版を使う場合:

```bash
chmod +x wireguard-install-tuned.en.sh
sudo ./wireguard-install-tuned.en.sh
```

対話形式で質問に答えると、WireGuard のインストール・鍵生成・ファイアウォール / NAT / TCPMSS / sysctl 設定・`wg-quick@<wg_nic>` の起動と有効化・最初のクライアント設定（事前共有鍵付き）の作成・QR コード表示（`qrencode` 利用可能時）まで自動で完了します。

### 対話プロンプトと既定値

| 項目 | 既定値 | 備考 |
| :--- | :--- | :--- |
| 公開 IPv4 または IPv6 アドレス | 自動検出 | クライアント設定の `Endpoint` に使用 |
| 外向きインタフェース名 | 自動検出 | IPv4 デフォルトルートから取得（`.` / `-` 対応） |
| WireGuard インタフェース名 | `wg0` | 15 文字以内 |
| IPv6 サポート `[y/n]` | 自動判定（IPv6 デフォルトルートがあれば `y`、なければ `n`） | IPv6 非対応環境でのブラックホールを防止 |
| サーバの WireGuard IPv4 | `10.66.66.1` | `/24` サブネット |
| サーバの WireGuard IPv6 | `fd42:42:42::1` | IPv6 有効時のみ質問（`/64` サブネット） |
| 待ち受けポート | ランダム（`49152`〜`65535`） | UDP ポート |
| WireGuard の MTU | `1360` | 指定範囲 `1280`〜`1440` |
| クライアントの PersistentKeepalive | `25` | 秒（`0` で無効） |
| プライマリ / セカンダリ DNS | `1.1.1.1` / `1.0.0.1` | Cloudflare DNS |
| AllowedIPs | `0.0.0.0/0,::/0`（IPv6 有効） / `0.0.0.0/0`（IPv6 無効） | 既定では全通信を VPN 経由に設定 |
| カーネルネットワークチューニング `[y/n]` | `y` | 16MB UDP バッファ + FQ + BBR |

### 管理メニュー（導入後の再実行）

`/etc/wireguard/params` が存在する状態でスクリプトを再実行すると、以下の管理メニューが開きます。

1. クライアントを追加
2. クライアント一覧を表示
3. クライアントを削除（無効化）
4. WireGuard をアンインストール
5. 終了

### 運用上の補足

- **ポート開放 / ファイアウォール**: 自宅ルータのポート転送、または VPS のクラウドファイアウォールで設定した **UDP ポート** を許可してください。
- **MTU の目安**:
  - 既定の `1360` は、PPPoE・IPoE（MAP-E / DS-Lite）・4G/5G モバイル回線を含む一般的な環境で安定しやすい値です。
  - 有線 LAN 専用プロファイルなど、経路 MTU `1500` が確認できる環境（macOS: `ping -D -s 1472 <サーバIP>`、Linux: `ping -M do -s 1472 <サーバIP>`）では `1420` を選択することもできます。

## サーバ上で作成・変更されるファイル

- `/etc/wireguard/params` — 以降のクライアント管理に使用する設定パラメータ
- `/etc/wireguard/<wg_nic>.conf` — WireGuard サーバ設定（既定: `/etc/wireguard/wg0.conf`）
- `/etc/sysctl.d/wg.conf` — IPv4（および有効時の IPv6）パケット転送設定
- `/etc/sysctl.d/99-wg-tuning.conf` — 任意の UDP バッファ・FQ・BBR チューニング（有効時のみ）
- `~/<wg_nic>-client-<name>.conf` — 生成されたクライアント設定（`/home/<name>`、`$SUDO_USER` のホーム、または `/root`）

## クレジット

本スクリプトは [angristan/wireguard-install](https://github.com/angristan/wireguard-install) をベースにしています。

## ライセンス

本プロジェクトは **MIT License** の下で公開されています。
