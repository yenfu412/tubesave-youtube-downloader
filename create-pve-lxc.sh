#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# TubeSave (YouTube 影片畫質下載器) — Proxmox VE LXC 一鍵建立與安裝腳本
# 請在 Proxmox VE 主機（PVE Host）的 Shell 中以 root 身分執行：
#   bash create-pve-lxc.sh
#
# 可用環境變數自訂規格（皆為選填）：
#   CTID=205 HOSTNAME=tubesave MEMORY=1024 CORES=2 DISK_SIZE=8 \
#   STORAGE=local-lvm TEMPLATE_STORAGE=local BRIDGE=vmbr0 \
#   NET_IP=dhcp PORT=8000 bash create-pve-lxc.sh
#
# 若要指定固定 IP，請加上 GATEWAY，例如：
#   NET_IP=192.168.1.50/24 GATEWAY=192.168.1.1 bash create-pve-lxc.sh
# ==============================================================================

if [ "$(id -u)" -ne 0 ]; then
  echo "錯誤：請以 root 身分在 Proxmox VE 主機上執行此腳本。" >&2
  exit 1
fi

if ! command -v pct >/dev/null 2>&1 || ! command -v pveam >/dev/null 2>&1; then
  echo "錯誤：找不到 pct / pveam 指令，請確認您是在 Proxmox VE 主機（PVE Host）上執行。" >&2
  exit 1
fi

# --- 預設設定（可透過環境變數覆蓋）---
CTID="${CTID:-$(pvesh get /cluster/nextid)}"
HOSTNAME="${HOSTNAME:-tubesave}"
MEMORY="${MEMORY:-1024}"
SWAP="${SWAP:-512}"
CORES="${CORES:-2}"
DISK_SIZE="${DISK_SIZE:-8}"
BRIDGE="${BRIDGE:-vmbr0}"
NET_IP="${NET_IP:-dhcp}"
GATEWAY="${GATEWAY:-}"
PORT="${PORT:-8000}"
UNPRIVILEGED="${UNPRIVILEGED:-1}"
ONBOOT="${ONBOOT:-1}"

# 自動偵測可用 Storage（若未手動指定）
if [ -z "${STORAGE:-}" ]; then
  if pvesm status -content rootdir 2>/dev/null | awk 'NR>1 && $2!="disabled" {print $1}' | grep -qx "local-lvm"; then
    STORAGE="local-lvm"
  else
    STORAGE="$(pvesm status -content rootdir 2>/dev/null | awk 'NR>1 && $2!="disabled" {print $1; exit}')"
  fi
fi

if [ -z "${TEMPLATE_STORAGE:-}" ]; then
  if pvesm status -content vztmpl 2>/dev/null | awk 'NR>1 && $2!="disabled" {print $1}' | grep -qx "local"; then
    TEMPLATE_STORAGE="local"
  else
    TEMPLATE_STORAGE="$(pvesm status -content vztmpl 2>/dev/null | awk 'NR>1 && $2!="disabled" {print $1; exit}')"
  fi
fi

if [ -z "${STORAGE:-}" ] || [ -z "${TEMPLATE_STORAGE:-}" ]; then
  echo "錯誤：無法自動偵測 PVE 儲存空間，請手動指定 STORAGE 與 TEMPLATE_STORAGE。" >&2
  exit 1
fi

if pct status "$CTID" >/dev/null 2>&1; then
  echo "錯誤：CTID ${CTID} 已存在，請指定其他編號（例如 CTID=205 bash $0）。" >&2
  exit 1
fi

echo "============================================================"
echo "  準備在 Proxmox VE 建立 TubeSave LXC 容器"
echo "------------------------------------------------------------"
echo "  CTID            : ${CTID}"
echo "  Hostname        : ${HOSTNAME}"
echo "  CPU / RAM / Disk: ${CORES} vCPU / ${MEMORY} MB / ${DISK_SIZE} GB"
echo "  RootFS Storage  : ${STORAGE}"
echo "  Template Storage: ${TEMPLATE_STORAGE}"
echo "  Network         : ${BRIDGE} (${NET_IP})"
echo "  Web Port        : ${PORT}"
echo "============================================================"

# --- [1/5] 檢查或下載 Debian 12 LXC 範本 ---
echo "==> [1/5] 檢查 Debian 12 LXC 範本..."
TEMPLATE_VOL="$(pveam list "$TEMPLATE_STORAGE" 2>/dev/null | awk '/debian-12-standard_.*_amd64\.tar\.(zst|gz)/ {print $1}' | sort -V | tail -n 1 || true)"

if [ -z "$TEMPLATE_VOL" ]; then
  echo "    本機尚未下載 Debian 12 範本，正在更新範本清單並下載..."
  pveam update
  TEMPLATE_NAME="$(pveam available --section system | awk '/debian-12-standard_.*_amd64\.tar\.(zst|gz)/ {print $2}' | sort -V | tail -n 1)"
  if [ -z "$TEMPLATE_NAME" ]; then
    echo "錯誤：無法從 pveam 取得 Debian 12 範本名稱。" >&2
    exit 1
  fi
  pveam download "$TEMPLATE_STORAGE" "$TEMPLATE_NAME"
  TEMPLATE_VOL="${TEMPLATE_STORAGE}:vztmpl/${TEMPLATE_NAME}"
fi
echo "    使用範本：${TEMPLATE_VOL}"

# --- [2/5] 建立並啟動 LXC 容器 ---
echo "==> [2/5] 建立 LXC 容器 (CTID ${CTID})..."
NET_OPT="name=eth0,bridge=${BRIDGE},ip=${NET_IP}"
if [ -n "$GATEWAY" ] && [ "$NET_IP" != "dhcp" ]; then
  NET_OPT="${NET_OPT},gw=${GATEWAY}"
fi

pct create "$CTID" "$TEMPLATE_VOL" \
  --arch amd64 \
  --ostype debian \
  --hostname "$HOSTNAME" \
  --cores "$CORES" \
  --memory "$MEMORY" \
  --swap "$SWAP" \
  --rootfs "${STORAGE}:${DISK_SIZE}" \
  --net0 "$NET_OPT" \
  --unprivileged "$UNPRIVILEGED" \
  --features nesting=1 \
  --onboot "$ONBOOT" \
  --start 0

echo "==> [3/5] 啟動 LXC 容器並等待網路就緒..."
pct start "$CTID"

for i in $(seq 1 30); do
  LXC_IP="$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}' || true)"
  if [ -n "$LXC_IP" ]; then
    break
  fi
  sleep 1
done

if [ -z "${LXC_IP:-}" ]; then
  echo "警告：容器尚未取得 IPv4 位址，將繼續嘗試安裝（請確認 DHCP 或網路設定）。"
else
  echo "    容器已取得 IP：${LXC_IP}"
fi

# --- [4/5] 部署 TubeSave 應用程式檔案至容器 /opt/tubesave ---
echo "==> [4/5] 部署 TubeSave 網頁程式至容器 /opt/tubesave..."
pct exec "$CTID" -- bash -c 'mkdir -p /opt/tubesave && base64 -d | tar -xzf - -C /opt/tubesave' <<'__TUBESAVE_PAYLOAD__'
H4sIAAAAAAAAA+w8+5MURZr+PH9FXRkG1djU9DwQ6bPxkMdKLAgH6J3R01dR0509U053VVlVPY9F
IpDTBQSU2xN3RTzW9bGsHi4r62oosP/L7XTPzE/+C/d9+ajKrMruGfBxdxFXEQxVmV9+mfm9M/PL
dsPQDlce+VGfCjxPTE/j/xO7dk7I/8Ozc9fOqZ2PTOycqkxPT048seuJRyoTU7smdz5iVH7cYbGn
FyduZBiPuH7izUXuopfoqbFZ/f/Rx+uGQZQYbrziN71gjH++FAe+eA9i8RYR8RbP9xKvI74S0g3b
XietTeYj4rY8fy4t8LppZS/qdLxZO3SjOCvrea2xdhR0jWbgN3tRRPzEbveSXkRig8OcpEiPBUHn
wDJp9pIgYi1CN5kHhALsGHyyimQlhCGI8r3+StnY7zWTsnHYi+Hv0TDxAt/tjI0l0Up1zICHg64k
TqsTjtGiZ/eecF486ew/fMyoGSejHqGlrMR54cDxE4eOPgc1rIm9SKIYkNqOw98cZ4wsN0mYGIco
7gNRFESsM9YE2j4X+MQwHsXxkqrhzflBRIp9H3Q78ZDOEcEYm3PbBWkOPTGTg/C599ihsvHsyZPH
DtCBwKDKxnHyco/EidLG7nqtVocsuRGxm0GU0n3f0eMnjqRVahNgTxj4ccakgyAFx3kh9nrkcPZ1
IgEGdoElokjFBX8Tr4lilGI7QYsQZ8x5vdJCNWwKgGfcmBwJWgSY+MzeEwec/YeOAz1QBCzHQVSO
U8JBBp1FYpVQ5kCwxk6c3Hvy0D4OnLYbN0w2BHNs/9F/eu7w0b37neNHj54UCIWQ23MkwfeWF1ml
EjZDTgZLfidwWyRyXgpm4xwKu7uA0Kz7uIZiVDbIMoihEyzQz9LYGHL74MEjxw78DHpk+mUvzXvN
ectst7shmTNLhhcbfpBwhrthSOWCsthKvKRDaubJ3iw54S4S47/OvG28GPTw2+jf+9PahXOrX19c
v3uh/+5Ns0Qb226r5WRMt6hwqdwu0zK30wmWnCDy5jw/rtXN7WZDruiSZD5oaSrmCRJEqSDLYRAT
qWZf4CdAlB37PZCJ2EPxNMuG+c87TvTm5kBESWsH8t93uwRxwMgJ137Ux4JJsLrusrMURAuIfbo0
hsxwOkFzAaBTq2QfhgKLVVapTajHSVSW3sBYNBrQ5NRpBHKart8kHYcsIvvkFhnKA1jHm4yNNTtu
HBv7uVDso807pEW130r1sMQMQQiwY2MvHn3+5PPPHHCeP37YOX4AEFE17IYwecaZyPwXaz5Jwvjp
6vh46WlraWlpxn6li/96sdecsaFsJQCbOUtmsOUr9GPGniWlcftxk9EfkB762XNHjx/YB2JPycnH
eshvB9wqWKlW8QGCxa4aMN/CxDZtgB/tIOq6ieO1sqIuwNIvmKa56LVIYKIBFK/AW9PttbzAZMKE
rw5DU03NNjIA6W12wynWmr5g2+60K7ec9ZLITYim6cTuSRMm1SJt0Cxn0e14LYeT0IE5WGIeJWPH
HmMWxKzKiQiOyacFlso2G4YICgvtwJxFXggGosQ7iF0fpPsXhJolFGcL/1D0ZQOlFkrB+vsJDGxi
skK7hDrWY7NDXJ+0mFTEvVkr2lafmRmvbn/afGrPKzPRjD+TNB7fBorjgPYg4hIfgGnYoO7UubWp
7eCoGF4VtynmzvggWsHALA5UMvakY9Ug4G/1Kodp2FF+FJx2HJLThovIyz3gQLLiJO6cNU+8ufmE
EkQlBQyI1Rl7agaEi5VsIBy3Of1z4/kO8Nx4dr9ZbDMxPa1pM/lz4x/14JUnNeAHe52OHv2uSQ24
FnJah/gEhxTfq/feXLv62fqdT4Wggr55QCwmRzEIlNXuJtWc7SobrR7IPEi7JPVtUNmkQamZlgF5
G2wQiApYCMjQwYHP4ejB64BOFYodcCBRsJzJFhYWpgPoLaxgUMlsJPcAnznki4USF0tEF9je9VvZ
3HTdWQi1HdhWqYBvfrIE7wJekUDmQxlJl0FYmgkTe8cDS6hqvkrbqqxNUogGw+YhHXhpxC4Nz/Vi
Yhzv+RgHMyeQ1uFjrt79ZnD9Mrjm/u1rg+uf9j+/sP7h+4BuB6Lrf/zr1W//8rczZ9c/u9i/fnNw
9ubatdc23vt2/fVP+je+Wv/gkhF60KkP0QsI5Y4IZvhyz4tIF72VnSwnRv/+pf4vL6//4RNAYqY9
l1iEu9LqOEGYxOi70joTMJDErNKQt5wV+4EDcYEPHi/WVYYdd6UDYU2xLl7wwjRKUqpP079LXjIv
ougXmRnaf9gSYyvB+gQHmpEUuYRxd6tjC/YJxoHw835qNGjm8+QcQ6g8Z15wOz3OF3PttQ8Gd66u
//7DwX9cGdz6iIVO63fOrd98w+SYhDxB/4iNSaooFHbOXeIuK1bAeBkT83qDIXwU4maQ61nQbeaz
UPQgVkbDyBSTaz3glxwbA0L89XRC7ewN9Qh6loeSkQ+MLtewJjjjJoyHEcewUHTLyEyf8LnQHmF8
vMWiaKGHbtC/OBeHzYUvUHi3ytAzRijFdgzBvaoiC2Sl1nG7sy3XaFcNtQ6fCWlKIBAwulqNRQIG
ARkwKuVCk7ZkYqjRyZmlXJOS+hkRXOKRmirnGcEUAiizq1c42zMQh1vfbF5FM59BZ9a9hLOWeqJT
TaldEtK1L4Dos5kY1MAZQiznoqAXgt+eXTHoEqlHZZr5J9qQ2cPZFUc4Y2oIwcgOCZVFuFcQu4zN
THbQC6iylAJw95gCsG8JgKsxh4POOMqCMFYVdjVhneH5fPnO8XAcT2FIMAQ6G5cbp9x8MM2RPAVf
3qEu0TkInJt13g6ZEUksYJnfsvgAoJhJ6lSllPUH0p+NkakCDYrD6cz0Q7Q7P/nENMZ87mLTpKPn
dERYs2TD+o3A+jZjnBBRTfxRznlYfJIAvJFok0okpwdHJq1mVQoojQVwW+IBlXOL1zxuWHlNQu0t
lTICxs0gUvULH2ozLEqvGiMQZQ0nTklrOGgbpYkOCjiTK8iHPLmApyKbEImV4EtxD6uW10XanL0q
kpa24DEI4maT35PW1U2HFpkNlerQPBNStYpXDxHYdJLdxIlDWb3TtZ+kD+nkgG6b4ika+hTIRKZT
stQZIWqn2P+nG3VgUA2Y03gcYeiIWdG02xg3HwplhmlTBLztU1ljfQuVJHpyjCZpzmyA+jodd5Z0
tIQzn7VBqotD8dpC4rUsGsIC84Vju/XTAnzmYrh7K0Zli33R/va+MDGc8Ninu1iZeNBO045BOuxe
GA4FLJaqJTle5LSVS0RDCbHTmXFtrDJFLcYpEsurqUBowLirrHK/poGgwoFITCGaoYnmE77BYp02
aQwFvgYWpzsrjDBAQQ0iaaWO6IYt33VN0WlViwaS1qG3qnKzqlijlEmaRswLV2X513UrlrNVybto
4HxCWrHTJdEcgipeWoXm4Q7jdBbpY+RKWpkcqxJ9aqFqLNIQaaEMLyCsXkK6Nv6JLRrMLRh/V0tF
4rTqQ6AZQmKzvDtYxBVMLAmvRHopdF6uGst1ISiNDKQYzHKBlvfe4io9OakXY796Q0T3OgeCvnlq
ssIjGAtfh6zPEUO6uFJjWYFoYvekQISvD4dImZXtgt77rRyjRmuhmXkDfDNH6Jp55NiUgXNemAXJ
31SXzMHHX66f+/PGjTu45zNKR6Z0tXyvEyGgTx2EpAicMXm5Fm+l/zl6IWu3Sq+b7w6+eecHoBdu
Bm9OL4AaTq+iyhSIpRJqCJGyYCUtyg1NItf0XqP/5o3+7y8iDb69lAfMkav/1882ztzATY4rl/u3
X13/8P18A0EwWDrnaiRi5UVLJlMuGM8AT8uWJZnvdWd91+so2yNpqbppnQHTAL0IHsvrvTzqugzX
qO+YaLDWvagjgii+KShtgFGWZD1hvCVtZ9HTNgWAlbC1Fm7h/du9PlCY7h5JtDJ7ITsmVNqmhbR5
Vt6cd30f2JxiXbvx8cZvv9149d9llOnOUzW1eZpa3H2A4F/pN1/H+pFxL3pkyWnCojNRGkrFClVS
7lUzJkj1S2Q2dOfo2YqCTi6nY8BdvKwZemB+BFqVPIwyTMkLA5DyLcEpuglwyrfYjmSbwr2whavc
l4JZC48A+fFV2di+fWHJjebAGYL3o9vD2fqVbmKmR47SZmXbYDjQddNTR0V5sKTOABo269dinZSG
wtVNBthyXPDkeLrpdYmNfyxx4kTPWHqhE3Ra9FCano0imWPSDPxWnJ42PVmp5CbiB0s5lFSvAici
3WCRZC5/2IwxVnnJa5UNGKOLs8ZdYSRkLIKdUmHxiZ3uoA2EVqQTLGOlOHySp1Cw1+kYheW10mEw
rEi/lgeqJm2ZpKN1cKgpiiKX7DAIGUKkVYE76kGxDhh7csoGH8SQ3ri4IACaO5p9wAtKNl3FA/3U
wfF8gaibRIQI4DJPJnEIbm3HItGACkfU89Pt+KKQR+Tlav6UNyciD3QAIilTgWZAIHUqiZv04ppJ
B20W6uZIzeSZDB/9aXD11zkI2qq2lQOV7+5ewgOV189v7RAFj050+7zMc4yN1AZZLEB3ipKCkslo
Qc1fLq3Ayk4w5GY2LNtjaFjS0pmTNiVnUyQhmGVBxv5XX6x+fWvwzleMnlgRwvKnxvYxSeLWVCmX
pyoEtGaoyTLjnKcy0FbSX4ZJSV5CxHSE7KLbUmpxYoNbH2/84YYxMT713d1rg1sf9q/f3Djz4dpX
19bP3RFJMbZtSw1h5d+EwdUqthQO8+HXQCVS/VNWRx5fGTqB31mhh/Mv25jbQDcHpQwGtvHv4NiJ
eszm+S2yDI5I6tXk+W90gxWqKDek2qAbdgjaxdmVhMS5tmQ5JE2spCtYLYjnhz2GHGuoAKWeD/9D
6xBGwVxE4tiZD4IFq5U/Xs6Zgq3JJpUgetw2JC/GXL3317W3b66feT0vmKUc+4GGLWbN2bcEILIr
MhBRIu+X4T6HAKQnW+IDFt8ys+oqM3IbpqMgccOOIx3RhrG/YTwOXngkWMayBqZtWdQniA5KNv0r
Ta+1bOQnwrtSaCCoCdIq65NmMz4jJ9s9YYJFjVWx3BFnBHxvW0GXZsq1MpxZmYy4khOdJSdsovm0
JBTjbHh0wc8GusfgO1egykMQQBBhoaIbXc+3JvCF15Vy23hsazRT8WK48aixF2t30Np0bkblMdSQ
JyuPlfE0Z5FEyXjb82Eh9guCpVi5e/djBWwQBUTgfvgwxYC3Q5PcXJiIYCCUsOOezORNpiaPKQ+u
Cm++sfr1F4MvX0Wbp3rLDk4RpOUpEEDd7A56UZyI02iLhtWlKp/ersrWZ7DrAWYwlZuByF4cMgPd
tvmjxgkaIKYjpzyEke/inNm52dBxwMbj0gwmdm51BpOFGRR4oCAaFhzhowuQeMcj3KAyvFo2yCKE
8HvsXBH1QSJDGehkV0plY0KzkctCBWGG8UO3U4xBBIeB1zyEdGjZUc0RaIsXzwNOlbdtfia4iS3a
ij3h8SvDqPiANObO7Ks+6JZHlGuAU7HwP7oFMspr5Nw59QW4vdlmeVMPaI9GyRI+w+SJDYzJFIYO
enniUFKINSnZG7adBCZ5/d6FwadvM6FXwyz5EaL3pBJzKV1l0ai2XkSo+loWAeHlDraIrEnL2SH4
NMFTbRN26TFJDrtGV74j/LlmMPmTwZFG+odg+WgzwiHVyNrof35pcP4KrKIG37zTP/uu3tKNZv2u
H4H1WzlV/am1ZEryCP0r51fvfbnx2W9YWic4N7Zv+93d8wcP4h7Xd3cvbEFpdv6/0uSekrR8CeIE
ljBNWMEE0f+6NQyeTamrF+ryONFzHu/7BAfDRZSJ55CTfY1pZxZ97ew3xpFjU3lJ1TMz56r0skNP
mL+HkhSFoDjXBxNprTjjgmEzkdYGSd9DpLk4B70kga7Yck7sQuClo8fYjZ+SPVGpxPZjmMZUEgth
kTabl3l174Fte5tVum2RHkRJOwW8b4Dgb1vM9X2Y3GFlxwHr60pJQwYtaDeDLxQ3lH0NkEjN/oyi
/VgvHwnwJK8plhc2LDlKULuujiymmwD1gkwUj0rprBbICh6sMfE+wFKa92pO/iSKkTaJItISCRBD
zjhVYH4cyLmuXJChhz/6U1A1EYFt/auudUTyWEYfplMgTFTsmfjxOzzTfFGU3sXE50GTwulAhiSG
43TV5PBs41E8VKPU80jpVC93O+anchvK1lZcEKlQXSDBQEN+ykS3Xr2ERPSmYn4hEeI4EaVVShNS
Q7qRZBO/FSPpLRNvTMrJtw150nT5hGPSTVS57CA27GnEuHrvl4ML91e/vtw/f3v97tf9c9+Aaxl8
cF6eqhARj7IDzS/tqCznsoRVGK+6zsonwUpo7LjXbnvLdodfSLIZU3P3MKiu6w0Fd1ZKGm3WHz1r
c/jGY9s8Vbztxaz1afsUDO20JD0PczSCpwMr+qMRFoxnsTlzp6990b/1m/Vzd9itkWJ4KcJK8CX5
uBIngFes6S64RNBSEQznWcsoUQRAHtUUpijsyx+v8JvTep3JhO4Bzr6+D9GlAxQd4QuHKSrQkKhc
H42zQyy1XCFJeoUUTSCUPWgM+xAkG0W2YaTbCvm2TMJRZBxOymHkzEgqHn66JT678Zx03dKcWZ6Y
nanXKzt2/31jexevKNNztAjirmbp+wnW9znohFEqmeNj/4AXu6nrGndDb3yeuJ1kHkwr/X0Hujhi
RdbQm23FVBi+TIEII1iQk0NG52Qwv+3wI1Vc2EiHxUU4/oMJAKX+vkGWlUGnhiEWnxt6aWVmMO3U
11flG81D5woBAT+2k67simgR/RsCgJugNzyG3BCWVIu5PuW3FiwNyx2M2GrTlZylbYEEe52auf7Z
RfSLr388uH5hcPX82rXXchf51/7yRf/9M7AWWr1/sf/JWYPeCq+Ojy8tLdl8cHgBfHwJLyM/vVgD
e28Mzr+TwlEYe5aMQ8V3ip6pV+Uydj3kFHdWpvRTXHvv8/6Fy2u/ut3/3b9qTuhhahvv/W7tq2sb
v72y/sm9wc0P+nffgpH+7czZ/u1z/dvnIVxgqgE+Tb4Pufo1vxLZv3qjf/Hq+ut3Btf/s38f1o2X
+pfv9N/649p7fx68+TG73QfADMnqt9+u3ruaI3L+vJ++doIAf3OB/1gK6pkT9Xxc0jhYJfJk5BiW
JsBAkyXXS2h7G1MvPN8Rv2NgiZey5iJqGSUwfwJPcW7NHTycFdMxOS+6gpdtcWPy8zP9t96Rr0vC
av4U9H/aLGmUN70KKiswXaSnaSnW0CwUnSoXsp1KP5WGD6MMKvLgrSur998rKjJTYfMn1rez38hq
xdSPp8Hk7hWr+TL3L3GtojrU/+MnG9feY6qj1RKe61ajP+tj459pCPLmyXK9OjE5Om+skBoj8t2U
3+8QWTFSKxkwl2PLKsCx6Jyw5NxAvnqF8MSknpgmGr/5q41rb4jN7lvFINrkUTTmW+SjaH5Cls/m
oFV4MKatSDMXhtZiYD68lufj6rqkIYe2Ssq6qxrarTK+nyLMFpqWrpdY+YyysqA3ap9y9f5UniU6
786kYPwUh1DsBJeQ1FBIuWtD7cMIiWMpWUoWVn6dC8W6Ve4oQzCdGYJ0vTu49VHqcvoX35VW1mRx
s8QweUhkUR0NWbRplC/DQLO6kO4GvReVSria7gGfYqc4t0wQKOZYQospzrSzGL2wCUubjEhNVcQg
0z2+OuDDGSYeWVwrNgf18sF3WQVQIbcRHUlV/AhWaau5u/yabzF/94eSBYo0mwUVAWeO+CRyMU6Q
mLM0jzsjuEArZNGyQINPEpd/LS9uBr5Pd7V1J9izQKsFpXQYKSQej1IZaTBa1RHPikc6LaNtYjRT
NU7hT87ZrV43jK1T2xj5tlWNbdRUbSuLFyhh9ILF4sarbw6u39h2unR6xp/x9ecQbHaFKpbkQX8R
xaIiK2x3g2YK2JXidNjmJem4YUxzl5QbRdKcVb2jO8hcu/Rk4CcTjKJMxPNHFprbs7wzDqPHrBs1
phbQ/KeyrJbGDoGppO9q1o2JlD3FkkO0ZMJHHKLIc9JmJmryMsTDNyUc9itRKZo0fVtPEXqggj6T
3sVjwskvcEhnLfzHN/Q46JUIaK3LWKJ9tJWx4d5pOt89RmU4K15i+bJyOjdiGH4zFXvCPdzh2Sfy
AzEr3UUrbhHrnvzW6aYNsp3l4dvKQyYhbTVvCo7kZNvQwt5KPN1S6y1tZOuexsja/27vW7vjKK5F
72f/iqINYYQ174celkRsBwcSnDjYkHMWcOTWTI9m8Mz0nJmWZcXRWoZAbLAN3MQ4gePECTHGMS/z
yMXHhmSt+1MSz0j+lL9w99716Kp+zcg25Ny11GBJXV3PXbv2q3btgnEoCCdPBD4SiZSHIa4aVR6j
Bkqcie7TTrYXZL8a0HG7JczYPBAMr5goNHAG3K7AFZzG9VlDeobn/V0GHKCDRzpR4TzaZ/We+zOn
E4fNvMpE1OVrlq9/RQp2iZKPsNTMTCYHNER+ijvhDY2Z9Cg2AoQJiz39tXbXczHwI4WdsqsN5rmr
dq/GZqYfElODIFI+XA2733nYw9yO3YOG1hxvq4NLzUybg8KB5imJfmX5r12BIWXJU3Aiho7GBz2I
60lkZuFeqZz2EP6TPmVW9UyQ814E+7PXyE816jw6PoYE9qx8i/Hb8MU4g/XFZyZ9Spct4zYtlT6F
o4qpTuhVvDp6iauO61mUEf+My2ZMJxQw3mPKaJoa1a/e4xrR1DNVgN5jOy80Nt59eonIum5OdbyE
JRBgkjmd/krPWbT71WZThMsS0lRQsBRFgjqF2IuSPZxkmqV/LGmTC6zSpNZvOU43lcsUzYOZodix
WqSkoJjsg6Xt1Jr2IsbVnbfQ/zVLedNcPdC0dxmONGA42Ad0xkljhNKeS2dtO266imlBxX8fl6+5
+do6CiNI263msVC+f0vvqQJo0ntX6nVHnMaESrVs6+p8SVDjQQyJ1naU0k0sVteF/wdovrS1q2T1
4ekLqPx89FtQI60EbRVjIHDEkrY5Jccps0fk/npSt2ZC3SLLs75jGjhIgu1oEtuzfuPPmxnFxm9g
7VOgH1GCBBLD2qe+hMW7rYH4nQ8AoBqgbw4uf8qtendOnRteuG56EjgdrKIm96r1aNyZ/1xxPcf3
Yhb6KFCGxbrdai3ZFEZXGZOf/Y/njhdy6eeOTz32vCVCj/pld2gLy/Q7igr5O8vqD9ueB4sLD9zt
9reTrRNmB9Yt/+Mj808f3p+efu7h5x4+oQ9r/WFteykykvCsAQa5xUSg5/RGj2Ptkxq1Dy7nLobW
wMptNat0tDrrgpCXQHLEb3/Z46pv48lqWPciHvWkHgg7BWI30Bq3t0Y98WNZI6/nIBPFAkTEQtMH
H9EihfGd18Nz6wSFjgpJfKSXRbEStMjZWXF4LdPw2i0jZqlerQ+7Kp/1eb++DK5wOpeQotkAejhv
rXj19LR+TkDR5khy3PcoTooPPlhcizSpi4ukey8utu1mZ3HRMiK8rxxrVl15lJFSuGbs9kFnONbs
AZ8koB388VOHEbWnc7mcJUQ6URa3cVIA3UnWcPvevAXqIv4HubG+efwxseNfHdx/jCd4zvWbaCP5
/gd4psT9D8X8VLEI+fKVXHH7/odv5RHh9xfmc5k8nXES+P0sJHdqoGI9j5+KaA3h20EL84VcoZzJ
Z/Ll/x/we/tJfjizyPq0/BtoI3n9F/K5UkW7/6VM679U2F7/38Yz98D3frzv8L8ffIzh5C/smMNf
rGUjM/5ZI/04DNvCVGDDC8D/5togdrJqA+VF4HokgFks63/iIggGiEEWaCm+b602ayA91RwgL06a
XiaB54L4Z7fS/ardcubzwD5FVeQtuZBwmQU/GKCutJjL8hKBbtScfrXXJAFa68nmZ1/dvvFajFPN
2c1T1zbOf3rnxRvDX59ipR/+4+SLGAK+C7+nCrkuOtJsfCEOtw3/8BU5ppy9feMK9ywZnj01+Pgd
6Yzy2sY7Lwvfy89PDS+8Pbj8V3/bXIy01ewcBckJBPluzxEbNRZr9Jz6vCUdduou7QW67nLLAVrd
R++euyjPlzovXO256KSOV3roFY1uN1vt9wuP1kEZb63N/8Dx9oKy0unvOuB23NnV5Yb33VIut7uc
y31HZPmR67m7DtmQ5fA+I8PuCvyb8jMebK30d/3APmr3PJsK8Nx6zhpoDC0bBN9Vu2vxQfe9NRCK
G47jhQGif+MDExJ1lr5kYCSPHpsvUcG5LMfwuSW3tkb11JrHGJeTLQxOlIaKWi1rgWTAOS6Vyu+e
212ye+KbWXSpB1xUfYFv/a7dMT6m23bvqMXsXtNON5q1mtOBCnsrjlYIix1bZnwFWQVYJSI8Kf2N
a22vexxEUJZjhRL8b6GKBACgSMR6NVARSfK1eetAvsCKx/KFNpRqpUuZMv7DxHy5Jd9KLD+dKTfy
FQvNCe5RWFEiysE+t+X2ZGpadixTUEkwC07V7s5bZKQ0kl9wmx2ZnjUGmYVRaqDKIqwSQUfKnCIT
ZoG5LExD1JRwTTpN4a8t1gRY9NdAPWwf4tYHPhNovoGJd1tNz4mbPlFRtdEU9XCHyL12bRnKDK+9
O7z0HneyuX3jo7+fvBLbP458Tm+BKyRzqLLIRvDvtCBdPob1ublJZmo4PVfvZSO/EHP3DzSV1zJ2
9RrSoNfzAw8LnEQGKOPw7P9GsviLz2//7XdA04C4cSoMJDFADzkx5DRUeBQRGbz99bmNrz8G6jeX
7S74FsY5PAtCECQ7xH54s2THVnqtNC4u1nHJOcv2HANntImlnaL0ag+IQwDpcfUYmUDEBY4g8DY/
7S8o/HvEghqxVAOrLMfyRbvMyixH/01lyrCySq1iWktNT2VyU/Sjlc5npmANZqbyY665e1pxgb7C
es8bvSqX0tjZdJGZY8hN0Y8W9jP97XU2QCAoieYzMCRuhcFocoEPiGKQ/ASWCX7jEkNEIWA5Vafh
tmCBjpAdtuCQi363gXbsFc+V5wrnLbdeD2bod4EDVRtO9SiQGjTVBzMIXb5mJAdhuLTieUA5OIz4
C6de6EHZ2+t11NLDRZJe8jqM47qkjBh5ct4a3njlztuXhR8jE7eP8cTwctC4FzITtdgqW+ReVJmP
r9Os8mQFeNSBCqu0kHUV7hEPw4sjAuOyHGjjgrULCrajg5USEK6SzEbVaHCvcAPc587yaabRQK8J
MsUabyJACHUW6nX4ZEI/yCGaI3OQ7YbK9btNkDJ7JlaY5DBcR3iMc1mk+joXQFKOA6KdpL0Y+rKn
xgT6Ad5SiT/T9F0133MR8+hLrMh0vyn8XLXZg+XCqlAFIl11jf8GAjEzLgoG16UumE0fK4NcVgTZ
K5O7V9qaJGLJmVVQP4zRX0PTJ5AxPFNApLC1H+HWvBM5V3QcU0xVHN/2c6ZR+g5JrAtzOLLO8kLU
oYB3oLP8K3dyVpH//EMFc2jqX+DWq7ksvaCMQm7rIi4c4f/GxUuDT64EfLT1Mwd3fnF14+vPAmcO
dNdoLmbxetQxApJ1jBHF0oqa03YP9hxCT21B82iXYkmn+21YsCDMvfLexicvI8ehhjhUbt86c+d3
745BUEzpOCvkSTXHSsDEXvWc/krLOyR2OGWneGq6il4YJoOIEZ21GacDDmku9MaiBUWQjRTnmu1l
6hhVcxizAfL3qvMW9KAFS1xw5RsfDy5esEIMUGE8Ff+ejJ4rm5VBcUHqJDk+l5vN5aIIWpBAh8aH
hohg1xsFrecka5tlhPwNYnohUFKrHitO99zVCEZrjO1pGVfYKIgBWKNItF+BnrvvAPj/fvLdpPyq
wWcAcfvjthaCICTZfl1Pgh5vVtWiFK7J7wSZw+4tow1qcall4wfS+Tuu20VXAIYnGenIOyDY4OJV
tarvXDiDh4NevwQYwv7+y9/MZe3RyyQSieHPJuFvUiZ+yj3tuW5LNxEEs/WdZdyBcWppz17qS6YG
f1OEBUPwEoF2/vj7we/PBLErkrCoujiNgT+e4fds+m1jq8yG9X1MMr++0yL3NMH+6MhRGo9Ei9kJ
oR5fc2wX46ogSx04WJoIzPf4glO4zzwWQqDPoc5ysVjvLT+9HeytMuFhP4ssyw6U9ozubXjN68tF
THWj2RGCGU94HN8XuC4MuvPmlReV4jw2n+U1PUm4YLbG8YODq2fDUIVZQ8cY3tjm6VNcPwchfXDh
4xi0JYFS+M0ftDH4uC9V8tR0F5NH8XSV23PD2rikGTLTIXIDCxXl3mELenypkBUloWWb+FU/gUiq
gQpHs/BQxYeF3EMx9C9emyIvKJ2L8xRdoVrQj1LELI8QyiXxHR/qPbt6NAj34PzutXvhIaMYjKLk
GmIUyZYY71Fhy1Y7EsUDw/NPfnvRTCKU+TGscCQ/jkVucisyMZuSxkNrnpVOHidoSDyXYOXKMweP
zijhVHM6Sh421YWeHwcQkmYL6IYiIDyOgMKZK/cfkccqDS7La5X+ZKQ/+uxWJpsd5Xa9wenrXBg2
2rfH46N8nabrruslSIN9+5hDJJ1Dn9ttIQ3vnX4iaj7u2uSwJftekU3ZBVYgu1ieFdKFRqkF741p
PZUVjmnvafjr8bL+ni48M/Wz8dS8fGb6XqxlCq0k6LjCd+fW74e/fk0Yif96FhQeLib94+TZwRtX
0L3swnXA43+cPLd55cLGtd+obTJ9v0s38Y6DjvFakMA0nXgaSJkw1d+kKbfASsfyebFhki61S6zU
gt+4TTLzrW2SjJhXDXZiaknw4LOiTryPZ58ZT0MUE7S8AmJhmg5YB+RVHtro2rXhb1+PUQdlWacb
sOAYmy1ON91ZAV0il4/ofliVaBQXNi+f2vzT11yPB42qGDIs8Ay3b90avvxGwKaLARMONdye12do
I/gLhgvg5rqwSp+kW9/TSAvjjpRvzUipMmqkI3e1N79+FZYvU+LwtzjM4vjDRHJjEpqIwd45+cad
F1/nVCmOhA0/vYlVQfr5v6rdeZSRr50fvHlua4PXVgd/xU07uZnH+ZovthtcDmfmgzODX7zC1+Xw
pavDX784vPjq4M3Tw8/f4ktn+OFrMD2Dk2du37yJgvCtryHxzsnz6FxAqDp45f3Bx/+tdxltq9gO
vvmsd447Q3BTidwKRwfRF/g+OAoRlAO3w/k+OICXvEL+1V4q28839QQ9Ir6JNpL9v4qVylRe+X8V
SoX/lcuXp/JT2/5f38Yz2wNKQe756fTS8izbWZ+qV+qF3ZTQX+nV7aqDqfQYqeQu0KKPhXrOsfnH
JbdXc3qQ6JSdQs1ITHNDPXyrFatOVbQBCgik5KfhvyWVklYmb/hWnioXS47/rb2CR57ZzqnpqXyl
ytPtKirqWHW1UClU9MR0A2Paw6elmXw1b+RP9906Fqo7MISC8UWNow4iWtWWI69icE/sb3k6V6wZ
qaqyXL1WL8nu4qYGgbUM/4lUNNSsQP72LJvuHjfS2jCwfCGQ2IIK8hWZ2G/YIOVRadAeuscZZGe9
5SU7VShNMvo3NYnHl0sTRgGsOscqWKAUU6IyMSnqLI6oE13D0n300mIWem4x4bnF0HMLXebR74te
2OF98J7GMxGAMuRpM8n2oi33gF09RO/7XbxTHmuDee8161oTbfQrY5ZyNGPoaAb1rTTpE4gNVWeS
HdqPyemnnOWVlt2bZOrT7h3rO3Y8MrnjkdnZJadO1+vCn3YdOTLi/JJ7PN1v/qyJWCmQFJKoFDK+
yR3IBiln28ZD/ABB7FzXrtWoDL3huZRlEtXTVRT5Z9kxu5fC5UTAMtJg2JRIg+Oeb/KTAikH8aqz
dLTpidQ2LNIGtYhkyG418bwvZkNdIc01HsCRTLlMfc9wlYY6Lpzm8DLbjsMe4CcgoBae0Xdt46Ns
dvzacrljjd16DfWWQziIv9PcjgBCD16921ppd3YTlI6nhdFoGuTK47t1yJGHgwk+xjNBT7KPsMPk
Rsceye7IcI86s/+ydRj9cof2FQD5cK06PUx+AQh5s74mfaVmGSFAesnxVh2nYzRbwBWTE0sKoUDe
ZGZrzQ6BdkSjy3YXAWXUQw59VJmARLHEASEBK98FwvFFLqvR0UliBidJOjJp9HiLPQ6Byf9Ei4Fo
Bc0MwGhaUYFCbpIVp/m/XKZQntAHTGfJTkisXhXDnMrlFKbj2VbEz1y557QJbx3PQ44Ac0RTkgba
UsBPWKvmWOdXy6vIZaamRRVGY2XeWHCt+XxkIhq0gpdN+PMxS/Sv77aaNbmOKX3CQKEy5MnnI+dx
ZmZGpvvwFK1J0j0RGiidhuKkxhiEYC6x3fdZjzYGSYd2Li3Vp2o5ucAOoF8hLi/dqZBDGJAGBm6u
kmlaJSWF3egjSLnxzFaa8EtHH77OAVqe57Z5ca1cI2+SUVx/AuG16QUtqd1N5TM4x5OsdGwVGE+m
iEgzEZpygV9RmFQUSGYSx4LfHeXqGOgUUihWqEjCpYhZWRKzEQhmYOoMx1QO+6efepLtFdRN+DRG
kzeNpIxCWDVV05GIyAsoGWJcHI9F23aNvnuw5vmxzVkD3ZAu9JkDnGlSq8NP5dAXY5+tu1XoFZ5N
bnYEK9YxV++VkBtDncsRfSpMx4gq0yTM4H9Jwgz2yXccDS6GcZkPTZqYBTEr6ZaD4qAU5pCzyu0U
vVV0sguveiXmTih+22/0SFTmpXdKN8Zgj812/AlH7o/v7oqHy8JP0FGMppbf0xgSUpodWDhNL4zl
FUGPI+UchaKI0awkSILq/eys5l2ZDAYCmfRIPBExsoSBJMC2utLr47eu25STqfpciVxWIvX+8V1j
QalBAGjzZbme5AKTKSY4ZknD4UCJIxhCW4uTSLksKBwTDfAmUYq7aSyKYo7CselSAs/Xp0sttyRS
2G/HzXxwod3V3EwGqaI5aQrKMbO207GdSq0Wu6LGoZPUju8FOnK5mC2EZczxCEHkJFUCk5Qj6VtS
KsmcS9FLTUpYEVN1/5afTrvvCgEoCx1hgFRjqv0p4JM923G91Cx03V5qAf0Jz32hWqgW8+HS3Dcn
qrhqXBC9lu05/54CuIXRQJWkgi4KTN4azlylrAMZGgHhruWuoobJhZdDwuUXhRfp/qspONI2oUQt
YzZnSZXgJIRz4XIZWLD6kQMBT8ds0P3SYRQMYEY59xDNdgcvGqXJwX6hetAnsc/Gy7XxFkGPz8V3
jzpr9R4FhqOMBDpXhKXQYNhz8WqeVLGSqzlc4lgXMNiDXqp9AgF3cPUlR+wyjLpk8H/O+gOwiCZI
QrAyV5NYTLqsjRLFaKmE4zCG84vQUHUP6mh+oVnGEiVGw05m0I2ZmfwS2vKC7eE+7YnIRaaDsWB2
lRyIEznbuHJtIiMyG0wrs8/9sz7wiRA4IhdOjqMxQQTlz1mGP6O70w3boaLlvoIyqmSCnsNjcHZD
2r5LaeKe2HqQY0zhKireC1tfbcB8kYZIci8H8RikPRqGsXx7yinWZiTJfIrco9k+dI9GmqG7S98X
dB5L2UvW5HxVv6Sb6gIqvEFl63bNOQT9cZ7uomY3zQGVBq0iSGb1nLTqe25b0Fuf9ewO0l+dh+WI
ifHIPIpWq7L5pLI5n3RndGfzBJVbavixtBTr8n3SqSYZvwhv04KGgUVri7sglXi7j6Ee0+RWjsyR
ZdnMmCwBMa3ewvnjFt2xF2WYxo5EqcD40Mle5/GCVGnWYXp3l17AwdWbKFNhdw0GtYQhx3jVpl99
AHz2EnRpxSPw9XgDyqbBcXE6bBCJUOmnK+NIsJq9HXcKwsx3aix9A9n7VLyK6OMeRSSQnC9ST/fz
Rlmlcko81W2p+XJUJ6VVzDR9FacpMcJUli/zStSUyY0H2gfx9yGoQjLPwcD1D0hk3F6TmB7edN6s
2q1o1MVByqMLW2KuIfZoCu1bsclNS+txgNT5EpI89RC2RkRpWepgQuTugUD/rWizCaYKEgVrMLae
IMZSldMZWbTSqbqpMS+jJbXFQEuVn2ygXAqH4gySGkuSGMv3VyQn3M/vUjzMj0Cw77DDsNqJJ5qH
I74Reaug6XUmBgURoOLLTPpZjMRdobFIsaIXI7Z9xqHP8qyGLsbdjf3rbmwwkfsukcJatMozFavL
36WRRTMxByU2glKGa81jiFsxhhbd1Jy0KT4tZkc7ARLet1KrPsnC6S8XPOyhLxI86GHi4nKvSVYi
/J2G9dFF0SfN92L7KJF0HdtLFSaR1YiQ7/l6b2IioBWGpT6lgYmmXX630De4PH2VGUGcLwdWRKZ8
d2KwEKJGzH0EPkbo3Am7HhpObtFAZABY1yvG2wvRtY96tb5Un4moNiNPR8XWrG0vjzIHaLUjYLaE
E3zG83HbIXR6KV0TzkhS6pwOWJaid7qENShsb4oDXVg8/obM+UmW4JhpCkAiccbGqkZ3eFH9tSxN
VQlAORnI8e4JWm8ohE0kdsQ7j3A1LA4/pLCA8vGWJUiqeipA10AlH8drQW3kxm6ciEuVNc3G1CYK
43BOZDDRjLMcJ3ptdbclCVvCYwirWqYTSL4QblH3uDMbhD4m+HIk7vrJGvD+A1XF2LrcdCT0x/MX
iTQccTZ9UBxHY3SWjDh14IRkotihz9k9GnuCxpx8WZPBglKucsrQD2hGL6XRPDxOXRtH4Qp3hI57
hhdkJXqmJgKlxVHNLSBIUgMGSQueKL0PjmLaWdATCRgQtrFvQY4NrMUxxfxo96ogsUIHUlNxuT9i
fiK/9IE23m5a0n5GAj/VmonbMCsnbphlzGO4hho9FablO51CrV6bigCl8iSLtqUYZ3ZNZT03klfH
N6ZPE7Fgcvgz9zW1hjPieqsA+NPNNiznWbEZl17GZvDWxh1otE2XyjVH3FwcvSVYKEzAnw/xLJo2
G50IosmoysbIMhVVdVQivAcWo1g+5Fgtjema1dw/6N5rdkHqAJFi5DZlsAwRNt+GrrXtm1GpfVqp
hs08Mm9OZjRmVJkq74IdbNHGGuc3pFm89H3BqbDXgLLZ0H4Luk9+j+RKdWmsxpz1Q97fhCZbijU0
je21qdN/5bm5Rd5fGof3+6fY75+Irhm3/SZ8Y/ZoGbsQhQ6+96tfqTr1HmFjiawkQq4DkKbpKppZ
fiMN0m+9Df248d2w+yQv6zh0iNm5iLX6RjHoSBcC0wcvRoUWxP/etkrDwIvbLM1XKuViSS7ePfwo
8X5+VJJcLPSgAN/Igq3ELFgyIBrBBrauaYa3a5LsfwFj7Mg9fbNz8V4ViUpVCMNH+4clHkPYmq9o
siaMRsDC/xCPMNMKXBQuhtGnIkph/+ixDYKJBu3witqS7OurAOZopKIYOZpiBKLcgx+aUU2sI1qs
WG12neMopx3fx7PmjKQkohxaIIK7sZcXE+zlFdPBm3t9KWu5f+g9ybG/MMLLQF8HlRGGn/tmPeBn
Ufh5/LswsSTqjHdratYAUUzeaB/lUZaPmKFGMbTHXoog2jPxprtAhVHeWeOJJr64G9i0L5X9PSHF
GDWO6Dsi5OikjnTXiT6eY/ZmPLsbNRUamXJwwiuecIMN+vVduv+KpbQzM5VpdOChwsaJlyT5MiCs
cAUFKwh6M4f8Uni2kK9PUmO8SMClJ6bi4C5cLBkBkuGXCtKi8UqFWHNEn9bvV0gGIwzEfaoz+CSf
/y8XcpWp4Pn/fCW3ff7/23hSqQk2vyD3hgC7VQh+Ns9qbnUFfSHwNrTHWnRJ2N61J2opLU6/EAex
pDqSlFBQRV/XyskI2ckNiijaWjkZsDypnApqbrTHA2aPHGBMuScxsBEUlu+Z/1xxemuHaCvF7aWs
jB9ZO1haOtInFBb+9VhUldUulkjqtH7/hNayFk87qbQedjtYGmNJjSxLAae0kkZ06KTSZhhprQYz
HnJSFYHIyTrwjPDFSXWYcY61bvhxhpOKa9GIg2VlkOGRxVU04lDrZEkZ2TqFHAyWlWGARxZX8YKD
NVBc35HFefTfYFmMMDiyKIUh1CdNRqlNKqki2WpNykixI8rxaLJaOT9Wa+IC8yO6hsqSw87IshTD
VR+oEWw1kSIZUVl1wqJHUR2nBh5uNaIGEQd1rF6IyKgRteAp5zFqwOijUaPAWKBjjYKChkbU8Jhn
j1Me44jqzETGa03kJiqoq0lgZEjRZOqiAo9qzRrhPUcWV3FAdRoZiueZSCfD0T/1oehhIZOqMcJH
6p3xww8m9kKL8BhdelQHgnEOjUGsdDHGSR+hdbBZPUqUD8NMunUQpDtQNNNvuKt4ZZSeBa+Lra90
OPWn6lqOx0QsR0mMOist8m7WPiEc4IuIiy0/Ss+KJ/BiRfgsYxWwZl9CHzfN5hmFrNY+AiMTNRpf
RGM/cJeeqEX34zG83PyQu9IjZmtkILR9ygFRA+9B9qveQbdRpx4IQ2xCKB76RGdQsRS3N7P5HTyC
nYXBQine3sbJNzavfD14+yqPZffPr/5r8MYng4tXVfrm1Y8GH79z+8ZHKrioiDj66rnNP787eOsN
85Koc5unrm1efUkF57O4ghiYebNTTIRH3zz1OQ//Zym1Sk6tINd71zynn1rCn3KsBApKYT//OeN/
zMHMTcibja3B5fcH19+484c3b391HcYheiSk307TQx75rLUX4x/9kH4eoJ/f32s9z7PSHEts4K/H
bCQb1BpPXG3ALLAUpi/Mg8pXKLHvfAdKzfEmMi2ns+w1WJrlZccZVZLlmXeLpOauXfxP42LrIw+e
gLwZz93fPO7U/EZy7FGWY6BhTqyzB09QQ882n18/Egc+4vWpKl5UbYBPpEiAbb5/cuPimeGHfxy+
dWN48drGpfcEzDAz5RXN82dC66b4nNW+qm5jLwcvvwz18gaOxFUaX6FZ2eabHwYr8wtSOcj+pIvX
VKKlsbOcwssxD//UgrJmwShgSakuxS39/UmM9KqDjV5Fg/C3P5oHRAkfok8+8cxjBt7hvdwH8Drt
essFBUIUgGEWKzl+DErmbJs5VdaHeFYoUjEL9KOrfiiYr2sjTUl1SJMU8OlMZCD5EBo10QfZylkT
BlwbbIEh0gF8G+uzD56AzKn2hPyrP7F+BLARPrb1pDCA+zZeIfozZ18LvQvkBe8puoNeAFg0KK8i
x087ZBjPTM+hABSp7LPPPZedfeRRa27h58/1nus85z2/K7tMt9r79wJkYGjtlPbeb4HCQoZihB8Q
DUtc97XImQHlnIjoNbCfx1BlSrX7y7KfSocKkDTIstvPwBW0DIUTRWESRtB2jzkpS0Quj2iNdGDe
nNFWqCq7VjPrie+UFUFY+453ELRanH3B3mRzStlVhv95JrLsNjKQah1oSrLKR5Gc4D09/DZFC/DD
0i+usrSqhJ6tjc1zl5dbPpgm2QOyj+GBrHTxmsF9ZDqgqMgKbtKckFSxNHFkgLiuOAJnJNVGKSPn
N2n31zpVbabwcrfHHbvlNVSTXm9NkXml0AJY7FW7CbqH41UbKStrd5t4iSQUlDOnhCqbBEueHYpm
XujjgBSbACqDWTJr3mKt1V1sQhm7hVMETIc+cKuCz2uYbo4IogXGub/+6caXv2L/90s2PP/J8I0v
WOmHGFH4YJEN3jx9++u/WLsjKwqgIcm7/ljWmQMSS3JvH7jH7g5u3dz86Lq4NGr/fizEbt96T4yC
4iXvsgIdGquV8L1VGgwM48eIde2z83UQ6mDmVfsJrRsXXZ36fHjxw+GfL+E1BGfetnwJwVwBIE/W
nB4/itJPmRxeE4glW9KZAZnIpXRoiMjzSkhWg3/UkK+5+X6RM82+yjRrZqIbXWSm3TzKsq+YRwqp
o7txZPDKpyD4YOfFUl1nG1c/Bgl24/xVHlf7iNahmOz6NahHjK7RlBJNevzwgScVAWVReoIPa4Il
sBWtHUFB/ImPrF519eG5rrzMg7Ye+I4DyHmwJNP53bEbQBGeJNbC8KPLHH35VWvDz36Foao5iN55
mQ9bhKF+WKKrJq7r1B9j7cssOg6t7wgK+XopX21hHCYw+sdsIICpetubZM3acWXM9hFyydRFq0BZ
PEcokyl58YBaXpA7g7oiTpH4pn+i9fkjjHeI2qLuS2+xXSwFPaAJMmcVOJdKIbZlNgd8c48HbAKa
g/WOd/mg0kDHN5IyUpB94hhQKw0+uml+gRO0yi9Hmti9wwBPf2WJK9sKZ0atFsbFNoR5Bkui3NPu
liwUqZ/udp3ePrvvpEAyBpr64AnMhXfuVSnf45lCpWSt8+R6t49V+fkgYR3+HSEYrR/RWpyNaLEY
2aK62umIGijCTl97fsURV3Xhuab4qPXqUM24916GG8CjMVFX8wRuDJPnXGLuLzJzA1+3FjgMaeNh
fYzr3YwTH7K0SFz07OXIOqIubYvoDyAV1ihwK6KmEXcJRFUJtIh6qanvhDMg8+O3iUAr5vSDTEH2
ESSUeD8c7gw1q0dh3aQMksEJr2GjMZkcPkGaDUtPk2l8gmxs7exptVKWefwG8FcRMKcFSzjQFblE
xTnWeTQdzAeaAxG9FSGNKnIzKUpPBIok0hLRYCTxkHWs+xKJT1K0wduwLju1fY1mq5aCGRC51yPE
bS5sEHMn4W6S9n0kuVeit2mIw4xCT9ZtZlhyt54/aJ3jMrXYOQgKneIKPNFXlSsCVhp8OYz8MrS3
ECHIhSrnGUdUbhJtf48p0+9VBRi4C0PHbraIMAp+ZewnBWTCgFmCKpHxOSaZ8brYJ31+QquUdpkC
NfJ+4Acto9xPisq7Ir5p2cmmFNlTbm2icrjDt8itTFpRNGRn8KoqWf2qs4ShrRdBGSOg7JRTb2yj
JOu+vsV+VD5t33CkBB8QreNUQVJjn+61UjACQ/sUirxmI4IcQsv0xULfwmDhBSOvnE64uNxf1RGS
mKbUI55L7B1bKaXbuiY1otZ2vIZbw7DxPz502JpU6dxppz/LTjBLzH/6MAhiFmTF4PHNKuFjFtVX
i637BTE41iz7waEf/yjDcbVZX0udQDV8lvmgAcoji6xvXUN+AJPdo7pW6TXwEGrHWWUcznzVOJ5c
hlzt4gYKEJyjAb6uAB8kgZz27TaUvZTT60VNMSRn2oDTuP+HTQuryOVPh2/RVV0fnNl49+bmtXO8
9eFvPxm8eWX40Z8g0VIt1JsdUKT9WdXm3ehKpNVHrKmnnwC485jWaOKE7kwycS5vEm+vd2qTzMHB
4ZEhZ9Fp2d0+yPXrykwUszajF5KxnRkgG/wsIcHi7bc23vylMBkZRsuqJ82bwtuT/93spPI5ePsR
0FSQE+S5QqgrNzERaFrsggYaB0kVKlf2ZWpoPmBkf+iIWdNeu5fhd7DwI1eylsiMYXYvzmBZkwL8
XG6XqROaThn5Xc26sbkaNCQIkwhgzuDi1cH1Fzf/9Dtu0RE4dvXc4OTbPpiZviMbqZazACI8MM/3
rdCYE/6yAksEsNSpmYrI4MvP+ByDDmEUAo38/V+ZOoTkjQHjTdKoCW2xnTsnLw1uXmGmAEpfJ9az
QmUZf+C426sPV76rQcpEYSXne06DV/985/JvoQ/whQ9PH1QMJ8EtvH1uu9tyQKRAC3nqBdxEnMSL
8JzH7U6t5RC5aaFHLqq2/AvJ1JLxcD8HSAWOhLhJpB3fsw+eoNrWpbidzbI9rVV7rc+c410XgGyL
HWpGAjdq8kq7ZxQ4ye5j9LQmfZHd4EaA0F61ZPGiJ7vjspkylWzOMofJhSWd18vt9fB6DpXj4iTq
sQJUmiKrKyhKOZE6bYJoESZzatX6UzVhUGiN8PraiUcHLy2xTj/5YPDKe8OXrvK739S19WpbFRes
z0wFuSNX0zh+2eOev06A34tJCfFNyjuCeQpuOXjjwuCvv4EVzXdx0ahEt6eGGSbvyWqv6RHeqJ4o
OAk7z09FDpOdq15RYE1YaUZCptvsOoddvb9KNgjlSsk+BE3VfmFhhmq5S7qUIWqCVL9vsiFZZwb/
cFKYKT5PteX2tfGtj4ceSDeHp98cvHaJ77pvnvr8HyfPcnwWEMSdsvV/nDx3ZFz0iBAfgRwAf8bT
TTW2BHPed3pq+c+yjn2suQyzJNYwiB+ey2zPA40YrXMMpCI64LMjfkAS25ENvH9j4+2vQm4IpzfP
vDe8eG3z1LXBmbc2v/x8cOomZ1h3bv0e8gwv/PfG//nD5quf4U2B5m22MPbh2VfvnH7rn1+9qtZI
GAQSAMK3pOVySTUD67q53DHWRSR9xj1SSb7ibe1IdhLsEqZuoFHtb9se77dcbQBiou0Vu/CsYTR5
XlNfeDZ/NFoN3AmIZ5CGv1RoDPyKd7RWoE0Q6SxZI42d7JXlZfJ9EaZbIOkxO8fG0EihnVjPAMM9
7uks7ok6kDBHYbT0n2FYDeOXWrE9dKqT7Tn4xCRM+VG22nB6DiI4MmTWbNOJCc9prclKueMH1rvS
pxsjgV8y7PYKlGv2hVUmQ9nRc8Rfqpq/j5DyYh16TN1NuQY0285hsnrrVqLjnpATAaxaOqIJB3oW
BULz06xWrGTHFisFS3FMpC+aLU0foSB7cQ5cGolj5nxPah/QtA865rNG6yeMN5AoHH4PJp4XCXyK
WEI++ontH86ycEziKlmeMBmoCo87dT3Ud5+V4H8eenZEYtvzupKLj/H6vP+iWeIiFUWOEpBEMiXo
inRfE/V9zxJgCVENa8IAg1iMiJZPEzKSCxnuwiDU2Z4+kGy75S77nVB/QZH9QlwibI8j/9irLve9
q4PS3I+edR+v1danLxb5pj+/90H/On2nKdYRTsz76L0q5QEasS0VzDF6LxeIJkvhUu7Szh/8miM9
Ef/aNc8KueAkBgZgzlmEJi5ZI+i/wwtfco5oTfo8rKshT1znIyxe0ZA2wJAAz1C+oH3dx6U4IUby
fWN9APTYdC6wymBZggig9t6Hv/4QmDkXjYX34bVf3fng/O0bnw3/8iLKwoHys1QtzMn49XKl+M4H
v+X7xkAEkDDcOhtZe0Qtg4/PgmT2z69ehLr4bv2dX1zd+PozvJn93OfoVEliysbFS4NPrgjfF500
+LOrp5KqqkYD/c8XMiX2CHcwFL9mabnppUAb0suQiaTqNFspNJKwNOui2xji6SzLRVEkKa2iqA8z
2W6CqJrq0T4HzO1hoHvuipfqTbLCdG4iLOWPi45xOlKQ292L4uAPJiCeG3MKatfljZduMrSyEqkM
O39snH934/wlVG5ufLj55yt0K/VLaKWF6X7pqtLQhCPKmpeutbrs9o0rg7cugQQLGDG4fhoYCscF
oSkRLgSsu1Crjm9JAwnoEGH/EnyAsIM86/ac0EKVvxMpwjjUIEKDiKfnidQ8xl96DCI/rtl/FCsY
nxHEEW5BTm7d3PjgDJ/n27duDc6QjU0j4jl/B258u7xmFPnWbfMaTpGV3pC5tZ0bnRBx/WKxCb0T
+oBK0bNhXIxZXUbTP+qaymxArSAhN5x5qen1gBqo3OKdSuRnCpZO8/4V+wucJgjGrtFPowMviEVA
VcDLIg+EELFMKKfazR0hcehIxS2CPLNvEwTcCuAUACdDlEWeO9VZxV0IMDmD15iChIJCFAty+m7r
mDMJRfD+gsDGu9A+ceXQBPgnK8RApYHXH6rWi8jzGNK7Hx+c647csJkX9oCUg/ljPAC69hqJzPN8
LdHmIC+QwUk1SLsJRVHSFNxgXkV6Rt8PED6XAX0IehtiD7HD1MV1kW0rImWYX/vzF7Zjh3QzbtgO
JWuG7tA3CYe6MADg2orVHsNF0LgbyBAYEO0PI64F4aeUNRzYY6bCJgsibqrvgeI79KqUd2zUvCrl
7V88t3ejoIjh6NtwAZ0lBsAjYOJEKL33DA8xYT7Rli3zC7CQbPMh4nGpq8DTP0KD5flLd85+snnt
sjVhDsBnLQHSwWubD7kuxfV/rN6PVC/vA30eNVknkqEpgXfys8HNK9yhmbfrb0CCivTLcyBUj4al
7Fe0zYRbJuPBEb/5LrRK2nzXF8AWHE98J+/grnyigB0r8o6BAeMI52Ou9rh9SF58H+9JtL07yb4d
EvaDikCsQJ/kKGBJU4CPvv4ONi0JDahxNtQEQUgvHiMPBY13fr1K4QIpxFt1e0f5cZw+q62gLC3G
baKMBL4Pk3jXx8gZ4aoENE2FmCyF5jkV9SOizv7KUrvpoT+lo1ElJ9PtkZjyPadur7Q8uep17ybt
sAzfI+E9UF/CbdHNyXjSJnhOR5wClod0xnP6NLugueZHHAOK2msx6qBrrVP6OGTkkoTeCAFQ61NY
j/P4XogQZfm+mYuuIM3ukmv3ahR7EZ1tTcUCi+l0KzRYj852kYuUT6tiRy6rzYpzbs9lqm775/Ty
XGbJyTZhefU93qrJPdSM07ewrS/6WEsUXPHR3NvUft/w4rXh66eHH742ePXa5mdfbVz/G+7lvXFB
MIf/+mL4+nuw1De/uoEb4n/85fDsq2yf12vteoZl2b52DX5zJzm0m+i0jM/js9IddFL5bj7vu+9C
kj59ePnMmB7HI/2NTUdWrBpFfuDFGVR2Za4Il1bpHCQcTyfjdv8mQnUk+6TGVJPkLhzhFju6d/aK
cQJiTI/ZhP2ZuN5FuGQqT2U++Tp7jJ9YYydXFDTi0oyJFGH64ofDOXQM+b7TwSMVTz/1BCpEIBDK
wNqMHZnDgKDH261Of95qeF53NptdXV3NrBYzbm85W8jlclnIYfGQYvNWpZSzRNzweatYgRfqq3t8
3sKgePAZTwdrhxDmak69b7jy80DW3xcRvlmzNm9B/cfzUIPF1viv44V5Kw9v9Ct4fgCvIHDrdZhX
yPuQxfrqCuB5a2e+XpgpTlnZpEIYFy1QLFfPTxVss9hc1uyqcf7AGNUceSzFggjjns9jLKvUzuUJ
vY25arMHs8eqAL5iAXJW16B30/AH9KlUkiV31qqFSqFilOy6rbVldPxFhweYu2JuejJfAejDb5g1
ViyVJqkmUQUPvWpUQTxCtgwNFyrTlogG2Kk2ECxtkNRajqrDKTtTzpKlh3uct/p2pw8LqtesW/4p
MByFpUdBBLDkAC1KP2SPf+8pdgik/WaV4W4cE+g+l8WWZe/mEOkWuDdekGcqvovo2hf4KhgM8pfs
KvKER4/N136yWlqd+enyv1V/MopF6w61oguaaQ239dG++rtPb9/8cHD54vDtT/CUaiWHJ5JwPMOv
Phh+9N7gkyvDM+fY30+eZ8O/nty8/uXm6VPDC9cHH/9t84+/ufOHjza+OAlZNBugdGqHug+7R9dc
9lO7dZQd8ogC+dmkb/0sm86XwsnC5R4qyRdniyWtoO/8juG8S4ViTtt0UacAZtkR5BCzFIEf4b4L
yMHuagM5sDe/4tXT05MPnhDEZF3z7tFMr7Nbmw29i5rLiLnRfkI34lLErnQBMByIn4x5ia+TjE4w
QQ5869J37VQSpMNMPd3yejbMFLr0dTEOKBQDbBOuH3hdXM2pwtszB2cs350R4D1TCGx5GZvqET3M
l0p6D/HV7yG+RfWw8EP2k613rlSc3mrnctNG5+BV6xweWI7o3H50OR3dO35ST+9fIR/cLxzVv6mC
3r2pgtY7eOmGuub3qjh2r2YqW+xUyYBZSQcZvIQ7deguOlXeKpoVjXVQ1JcBvIQ7dfvr1/nu8tb7
VkjAMs2rxHDrGrmQ291iukizLbuNB/4hhR1d6vZD3R++95fNU1/gtjiNQHa8CH+rHReL1+d3vFjI
lLcIVuwWbdMY3YKUmG5dfXt488KIbvH6/G7lZ7berZKtd6m0hw1evzR4/wz3Ewh1a/C3D+6cvIQb
Pm+e4373fueoJr9zJsTyxUwCIqrJVmkoIPssWsi+RlCK3TvWJ/Dnvzps6faz/Ww/28/2s/1sP9vP
9rP9bD/bz/az/Ww/28/2s/1sP9vP9rP9bD/bz/az/Ww/28/2E3j+H1pBZzwAQAEA
__TUBESAVE_PAYLOAD__

# --- [5/5] 在容器內安裝 Python、FFmpeg、yt-dlp 並設定 systemd 服務 ---
echo "==> [5/5] 在容器內安裝 Python、FFmpeg、yt-dlp 並設定開機自動啟動..."
pct exec "$CTID" -- env PORT="$PORT" bash -s <<'__INSIDE_LXC__'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update -qq
apt-get install -y -qq python3 python3-venv python3-pip ffmpeg ca-certificates curl

python3 -m venv /opt/tubesave/.venv
/opt/tubesave/.venv/bin/pip install --quiet --upgrade pip
/opt/tubesave/.venv/bin/pip install --quiet --upgrade -r /opt/tubesave/requirements.txt

cat > /etc/systemd/system/tubesave.service <<EOF
[Unit]
Description=TubeSave YouTube Video Downloader Web App
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/tubesave
Environment="PORT=${PORT}"
ExecStart=/opt/tubesave/.venv/bin/uvicorn app:app --host 0.0.0.0 --port ${PORT}
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

cat > /usr/local/bin/tubesave-update <<'EOF'
#!/usr/bin/env bash
set -e
/opt/tubesave/.venv/bin/pip install --upgrade yt-dlp
systemctl restart tubesave.service
echo "yt-dlp 已更新完成並重啟 TubeSave 服務。"
EOF
chmod +x /usr/local/bin/tubesave-update

systemctl daemon-reload
systemctl enable --now tubesave.service
__INSIDE_LXC__

LXC_IP="$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}' || echo '<容器IP>')"

echo ""
echo "============================================================"
echo "  TubeSave LXC 建立與安裝完成！"
echo "------------------------------------------------------------"
echo "  CTID        : ${CTID}"
echo "  網站網址    : http://${LXC_IP}:${PORT}"
echo ""
echo "  常用維護指令（在 PVE 主機執行）："
echo "    查看服務狀態 : pct exec ${CTID} -- systemctl status tubesave"
echo "    更新 yt-dlp  : pct exec ${CTID} -- tubesave-update"
echo "    進入容器     : pct enter ${CTID}"
echo "============================================================"
