# vision-infra

`vision` 프론트엔드와 `videonizer` 백엔드를 한 번에 띄우는 운영용 인프라
저장소입니다. **앱 코드는 들어 있지 않습니다** — 배포 토폴로지(엣지
nginx, postgres, minio, 리버스 프록시 라우팅)와 환경별 override만 관리합니다.

```
┌──────── nginx (edge, :80→301, :443 TLS) ────────┐
│                                                 │
│   /v1/* (auth/me/login/callback 포함), /healthz  │
│                       → videonizer:8000          │
│   그 외               → vision:3000              │
│                                                 │
└────────────────────────────────────────────────────┘
        │                    │
        ▼                    ▼
   videonizer            vision (Next.js
   (FastAPI)             standalone, Node only)
        │
        ├─→ postgres:5432 (메타데이터)
        └─→ minio:9000 (오브젝트 스토리지)
```

엣지에서 TLS 종료, :80 은 `/edge-healthz` 만 남기고 전부 :443 으로 301
redirect. HSTS 헤더 1년. 세션은 `/v1/auth/callback` 가 발급한
`access_token` 쿠키가 단일 origin 안에서 vision/videonizer 양쪽에 보이는
구조 — 자세한 흐름은 `docs/architecture.md` 의 "Auth & session boundary" 절
참고.

## 운영 모드

세 가지 모드 중 하나를 골라서 띄우면 됩니다. 각 모드는 자기 레포의 `.env`
하나만 보고 동작합니다.

| 모드 | 시작 위치 / 명령 | 필요한 .env |
|---|---|---|
| A. vision 단독 | `cd vision && npm run dev` 또는 `docker run --env-file .env vision` | `vision/.env` (전부 비워도 부팅, UI 만 동작) |
| B. videonizer 단독 | `cd videonizer && docker compose up -d --build` | `videonizer/.env` (REGISTRY_URL/IMAGE_PREFIX 외 비워도 부팅) |
| C. 통합 스택 (이 레포) | `cd vision-infra && docker compose -f docker-compose.yml -f docker-compose.{dev,prod}.yml up -d` | `vision-infra/.env` (단일 소스) |

통합 모드(C)에서는 sub-repo 의 `.env` 가 사용되지 않습니다 — 이 레포의 `.env`
가 모든 서비스 환경변수를 책임집니다. `.env` 가 비어 있어도 `REGISTRY_URL` /
`IMAGE_PREFIX` 만 채우면 합리적 기본값으로 부팅하며, `.env.example` 의 vision
런타임 URL 3개(`VIDEONIZER_URL` 등)는 빈 값 = 엣지 nginx same-origin 라우팅이
기본이므로 localhost/IP/도메인 어디로 접속해도 CORS 없이 작동합니다 —
`ALLOWED_ORIGINS` 는 split-domain 운영이거나 dev override 가 :8000 으로 직접
호출될 때만 의미가 있습니다. (세션 쿠키를 쓰는 split-domain 운영에서는 `*` 가
무효이므로 명시적 origin CSV 가 필요 — videonizer 의 `.env.example` 참고.)

## 어디서 뭐를 바꾸나 (cheat sheet)

`vision-infra` 는 **배포 토폴로지** 만 책임합니다. 코드와 스키마는 앱 레포 소유.

| 바꾸고 싶은 것 | 어느 레포 | 어느 파일 |
|---|---|---|
| 프론트엔드 페이지 / 컴포넌트 | `vision` | `src/`, `app/` |
| 데스크톱 에이전트 (exe, 다운로드 이미지) | `vision-agent` | `src/`, `dist/`, `Dockerfile` |
| 에이전트 다운로드 경로 (`/downloads/`) | **`vision-infra`** | `nginx/conf.d/default.conf`, `docker-compose.yml` 의 `vision-agent` |
| FastAPI 라우트 / 비즈니스 로직 | `videonizer` | `app/routers/`, `app/main.py` |
| **DB 스키마 / 마이그레이션** | `videonizer` | `app/models.py` + `alembic/versions/` |
| 모델 가중치, ffmpeg 옵션 | `videonizer` | `weights/`, `app/normalize.py` |
| SSO IdP 메타데이터 / JWT 발급 로직 | `videonizer` | `app/routers/auth.py`, `app/auth.py` |
| nginx 라우팅 (`/v1` 등) | **`vision-infra`** | `nginx/conf.d/default.conf` |
| TLS 인증서 (dev/prod 동일) | 운영 호스트 | `/appdata/certs/vip/sso/{fullchain,privkey}.pem` (base compose 가 :ro 마운트) |
| IdP 서명 인증서 (dev/prod 동일) | 운영 호스트 | `/appdata/certs/vip/idp/saml-signing.pem` (base compose 가 :ro 마운트) |
| postgres 익스텐션 (스키마 *전*) | **`vision-infra`** | `db/init/*.sql` |
| postgres / minio 리소스 한도 | **`vision-infra`** | `docker-compose.prod.yml` |
| 유휴 부하 필러 실행 방식 (우선순위·한도) | **`vision-infra`** | `docker-compose.yml`, `docker-compose.prod.yml` |
| 유휴 부하 필러 동작 / 가동률 기록 | `videonizer` | `app/loadfiller/` |
| GPU 워커 (학습·추론 실행, GPU 유휴 채우기) | `videonizer` | `gpu_worker/` — GPU 서버에 따로 설치 |
| GPU 워커 연결 키 | **`vision-infra`** | `.env` 의 `GPU_WORKER_API_KEY` |
| 서비스 의존성 / healthcheck | **`vision-infra`** | `docker-compose.yml` |
| 운영자 env (레지스트리, 자격증명, 태그, **AUTH_***) | **`vision-infra`** | `.env` |
| 권한(RBAC) 정책 · 기능별 게이트 레지스트리 | `vision` / `videonizer` | `AUTHORIZATION.md` (정책 소스 `videonizer/app/permissions.py`) |
| CI 빌드 로직 (재사용) | **`vision-infra`** | `.github/workflows/reusable-build-push.yml` |
| CI 빌드 호출 (얇은 caller) | `vision`, `videonizer` | 각자 `.github/workflows/build.yml` |

### 자주 헷갈리는 경계

- **DB 스키마는 `videonizer/alembic/`**, `vision-infra/db/init/` 이 아닙니다.
  `db/init/` 는 마이그레이션이 돌기 *전* 에 있어야 하는 것 (익스텐션, 역할,
  권한) 만. 테이블 / 컬럼은 항상 alembic 으로.
- **vision 컨테이너는 단일 프로세스 (`node server.js`, :3000)** — TLS / 라우팅 /
  body 한도는 모두 컨테이너 밖의 리버스 프록시 책임. `vision-infra` 가 띄울 때은
  엣지 nginx 가, 단독 배포 시엔 외부 nginx/Caddy/ALB 가 그 역할.
- **`videonizer` 의 자체 compose 는 백엔드 단독 dev 용**. 운영엔
  `vision-infra` 가 띄웁. 서비스 이름 (`postgres`, `minio`) 은 양쪽이
  같으므로 백엔드 코드는 어느 환경에서 돌아도 동일.
- **세션 쿠키는 videonizer 책임** — vision 은 `/v1/auth/me` 를 폴링해서
  로그인 상태를 읽기만 합니다. JWT 서명 검증을 vision 의 Edge middleware 로
  옮기지 마세요 (서명 키 분산 문제). middleware 는 쿠키 *존재* 만 확인하고
  실제 검증은 항상 videonizer 가 합니다.

---

## 디렉터리 구조

```
docker-compose.yml         # 베이스: 전 서비스 정의 + healthcheck + 의존성 + cert 마운트
docker-compose.dev.yml     # dev override: 로컬 빌드 + 포트 노출
docker-compose.build.yml   # build override: 운영용 이미지(runner 스테이지) 빌드/푸시 전용
docker-compose.prod.yml    # prod override: 운영 storage 바인드 마운트 + 리소스 제한
nginx/
  nginx.conf               # 글로벌 nginx 설정
  conf.d/default.conf      # 라우팅 규칙 (:80→:443 redirect, /v1 → videonizer)
  cert-init.sh             # /appdata/certs/vip/sso 의 TLS 인증서 검증자 (누락 시 fail-fast)
db/
  init/01-init.sql         # 첫 실행 시 postgres에 적용되는 init SQL
docs/
  architecture.md          # 아키텍처 + 라우팅/auth 경계 + K8s 확장 노트 (영문)
scripts/
  dev-up.sh                # dev 호스트: 형제 앱 레포로 통합 스택 기동 (핫 리로드) → healthy 확인
  build-push.sh            # 빌드 PC: 앱 레포의 origin/main 으로 이미지 빌드 → 푸시 (../vision-agent 가 있으면 그 이미지도)
  deploy.sh                # 운영 호스트: 이 레포 최신화 → 이미지 보관·pull → 재시작 → healthy 확인
.github/workflows/
  reusable-build-push.yml  # 앱 레포에서 호출하는 재사용 워크플로
  deploy.yml               # 운영 배포 워크플로
.env.example               # 운영자 환경변수 샘플
```

## 이미지 경로 컨벤션

모든 이미지(앱 + 베이스)는 단일 private registry 경로에서 가져옵니다:

```
${REGISTRY_URL}/${IMAGE_PREFIX}/<name>:<tag>
```

미러해야 할 이미지 (예: `harbor.example.com/paikku/` 아래):

| name | upstream |
|---|---|
| `vision` | (CI 가 자동 푸시) |
| `vision-agent` | (`scripts/build-push.sh` 가 푸시 — 선택) |
| `videonizer` | (CI 가 자동 푸시) |
| `postgres` | `docker.io/library/postgres` |
| `minio` | `docker.io/minio/minio` |
| `nginx` | `docker.io/library/nginx` |
| `python` | `docker.io/library/python` (cert-init / videonizer 베이스) |
| `node` | `docker.io/library/node` (vision 베이스) |
| `ffmpeg` | `docker.io/jrottenberg/ffmpeg` (videonizer 베이스) |

`REGISTRY_URL`/`IMAGE_PREFIX`/`REGISTRY_USERNAME`/`REGISTRY_PASSWORD` 는
`.env` 에서 설정 (CI 에서는 GitHub repo/org `vars` + `secrets` 로 동일한 이름).

## 사전 준비

### 1) 레포 레이아웃

상위 디렉터리에 `vision`, `videonizer` 레포가 형제로 클론되어 있어야 합니다.

```
parent/
  vision/
  videonizer/
  vision-agent/   (선택 — 에이전트 다운로드를 제공할 때만)
  vision-infra/   <- 여기
```

### 2) 인증서 디렉터리 (dev / prod 동일)

base compose 가 다음 두 경로를 :ro + `create_host_path:false` 로 마운트합니다 —
디렉터리가 없으면 compose-up 이 즉시 실패합니다 (self-signed 폴백 없음).

```bash
sudo mkdir -p /appdata/certs/vip/sso /appdata/certs/vip/idp
```

- **`/appdata/certs/vip/sso/{fullchain,privkey}.pem`** — 엣지 nginx TLS 인증서.
  운영엔 실제 인증서를 배치. 로컬 dev 라면 self-signed 를 직접 생성:

  ```bash
  sudo openssl req -x509 -nodes -newkey rsa:2048 -days 365 \
      -subj '/CN=localhost' \
      -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' \
      -keyout /appdata/certs/vip/sso/privkey.pem \
      -out    /appdata/certs/vip/sso/fullchain.pem
  ```

- **`/appdata/certs/vip/idp/saml-signing.pem`** — IdP 의 id_token 서명 검증용 RSA
  인증서. `AUTH_DEV_MODE=true` (기본값) 일 때는 파일이 없어도 동작 — 디렉터리만
  존재하면 mount 통과. 운영 (`AUTH_DEV_MODE=false`) 에서는 IdP 발급 인증서를 배치.

### 3) 스토리지 / 로그 / 백업 디렉터리 (운영용)

운영(`docker-compose.prod.yml`) 에서 postgres / minio / videonizer 는 모두
컨테이너 안에서 **UID/GID 1000** 으로 돌고, 데이터·로그를
`/appdata/storage/vision`, `/appdata/logs/vision` 밑으로 bind-mount 합니다.

호스트 디렉터리는 compose-up 전에 **반드시 UID 1000 소유로 미리** 만들어
둬야 합니다. 그냥 `mkdir -p` 로 만들면 root 소유가 되고, docker 가 알아서
만들게 두면 역시 root 소유로 자동 생성됩니다 — 그 상태에서는 videonizer 가
부팅 도중 `/srv/tmp` 에 쓰지 못해 EACCES 로 실패합니다 (postgres / minio 도
같은 패턴).

`install -d` 로 소유자·권한을 한 번에 박아두는 게 가장 안전합니다:

```bash
sudo install -d -o 1000 -g 1000 -m 755 \
  /appdata/storage/vision/postgres \
  /appdata/storage/vision/minio \
  /appdata/storage/vision/temp \
  /appdata/logs/vision/postgres \
  /appdata/logs/vision/videonizer \
  /appdata/logs/vision/nginx \
  /appdata/backup/vision
```

이미 root 소유로 만들어진 상태라면 (예: 이전 compose-up 에서 docker 가
자동 생성), 재배포 없이 다음으로 복구할 수 있습니다:

```bash
sudo chown -R 1000:1000 /appdata/storage/vision /appdata/logs/vision
sudo docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d
```

> 로컬 dev (`docker-compose.dev.yml`) 는 postgres/minio 데이터를 named volume
> (`pgdata`, `miniodata`) 으로 쓰고, videonizer 의 `TEMP_DIR` 도 컨테이너
> 내부 경로를 그대로 씁니다. 따라서 이 섹션은 운영 호스트에서만 필요합니다.

## 로컬 dev 실행

```bash
# 1. 환경변수 준비 (레포 루트의 .env 가 단일 소스 — compose 가 자동 로드)
cp .env.example .env
# 최소: REGISTRY_URL, IMAGE_PREFIX, REGISTRY_USERNAME/PASSWORD 만 채워도 부팅됨.
# 나머지(DATABASE_URL, MINIO_*, ALLOWED_ORIGINS 등)는 빈 값일 때 compose 의
# ${VAR:-default} 또는 코드 기본값(ALLOWED_ORIGINS=*)으로 자동 채워짐.

# 2. 레지스트리 로그인 (1회 — ~/.docker/config.json 에 캐싱됨)
docker login "$REGISTRY_URL" -u "$REGISTRY_USERNAME" -p "$REGISTRY_PASSWORD"

# 3. 스택 기동 (베이스 이미지는 pull, 앱 이미지는 sibling 레포에서 빌드)
# 사전 준비 #2 (인증서 디렉터리) 가 끝난 상태여야 합니다.
docker compose -f docker-compose.yml -f docker-compose.dev.yml up -d --build
```

3번과 사전 준비 #2 는 `scripts/dev-up.sh` 하나로 대신할 수 있습니다. 엣지 TLS
인증서가 없으면 self-signed 로 만들고(sudo, 이미 있으면 건드리지 않음), 기동 뒤
서비스가 healthy 가 될 때까지 기다린 다음 nginx 를 reload 합니다.

```bash
scripts/dev-up.sh                  # 세 레포를 지금 체크아웃된 그대로
scripts/dev-up.sh <브랜치>         # 이 레포와 앱 레포를 origin/<브랜치> 로 바꾼 뒤 (없는 레포는 origin/main)
```

폐쇄망(에어갑) 빌드:
- 기본값은 **공용** 입니다 — 외부망 / 공용 인터넷 CI 러너에서는 `.env` 에
  추가 설정이 필요 없습니다 (npm/pip 가 공용 레지스트리로 폴백).
- 사내 Samsung Nexus 같은 폐쇄망 미러를 써야 하면 `.env.example` 의
  `NPM_*` (vision) / `PIP_*` (videonizer) 주석 줄을 해제하세요. compose 가
  `.env` 를 읽어 vision / videonizer 빌드에 build args 로 흘려줍니다.
- 다른 사설 미러를 가리키려면 같은 줄을 명시적 URL 로 교체.
- `--build-arg` 를 손으로 타이핑할 필요 없습니다 — `.env` 만 만지면 됨.

### 데스크톱 에이전트 다운로드 (선택)

`../vision-agent` 를 클론해 두면 `scripts/dev-up.sh` 와 `scripts/build-push.sh` 가 그 이미지도 함께
다룹니다. 이미지는 exe 를 **빌드하지 않습니다** — `vision-agent` 레포의 `dist/` 에 들어 있는 exe 를
nginx 이미지에 담기만 하므로, 폐쇄망 빌드 서버에도 Rust 도구가 필요 없습니다.

- 엣지 nginx 가 `/downloads/` 를 이 서비스로 넘깁니다 (`/downloads/vision-agent.exe`,
  `/downloads/version.json`).
- compose 에서는 `agent` 프로필 뒤에 있는 **선택 서비스**입니다. 이 서비스가 없어도 스택은 그대로
  뜨고, `/downloads/` 만 502 로 응답합니다.
- `scripts/deploy.sh` 는 레지스트리에 `vision-agent` 이미지가 있을 때만 함께 배포합니다.
- 태그는 `.env` 의 `VISION_AGENT_TAG` 입니다.

기동 확인:

```bash
curl -sS http://localhost/edge-healthz                  # nginx 자체 (:80 헤스체크)
curl -skS https://localhost/edge-healthz                # :443 헤스체크 (self-signed 검증 skip)
curl -skS https://localhost/healthz                     # videonizer healthz (프록시 경유)
curl -skS https://localhost/v1/auth/me                  # 미로그인 → {"authenticated":false,"user":null}
curl -skS https://localhost/                            # vision 프론트엔드
curl -skS https://localhost/downloads/version.json      # 에이전트 다운로드 (vision-agent 를 띄웠을 때)
docker compose ps                                       # 모든 서비스 healthy 인지
```

### 이미지만 빌드 / 푸시 (워크플로 안 쓰고 손으로)

용도가 둘로 갈립니다 — 어느 스테이지를 빌드할지에 따라 override 가 달라요.

**(a) 운영용 이미지 (prod 가 pull 해서 쓸 이미지)**

vision Dockerfile 의 마지막 스테이지 (`runner`, `node server.js`) 와 videonizer 의 prod
이미지를 빌드해서 레지스트리로 푸시. 빌드 전용 override
(`docker-compose.build.yml`) 를 쓰면 `.env` 의 `VISION_TAG` / `VIDEONIZER_TAG` 가
이름·태그에 자동으로 박혀서 `docker tag` 따로 안 해도 되고, prod 호스트가
pull 하는 이름과 자동 일치합니다.

```bash
cd vision-infra
docker login "$REGISTRY_URL" -u "$REGISTRY_USERNAME" -p "$REGISTRY_PASSWORD"
docker compose -f docker-compose.yml -f docker-compose.build.yml build vision videonizer
docker compose -f docker-compose.yml -f docker-compose.build.yml push  vision videonizer
```

> ⚠️ `docker-compose.dev.yml` 위에 쌓으면 안 됩니다 — dev override 가 vision 에
> `target: dev` 를 박아서 prod 용 `runner` 가 아니라 `next dev` (HMR) 스테이지가
> 빌드돼요. 빌드 override 는 base compose 위에만 단독으로 쌓으세요.

**(b) HMR 켜진 dev 컨테이너 빌드 / 디버깅**

기존 dev override 그대로 — `target: dev` 박혀서 `next dev` 가 동작하는 이미지가
만들어집니다. 푸시하면 안 됨.

```bash
cd vision-infra
docker compose -f docker-compose.yml -f docker-compose.dev.yml build vision
```

**raw `docker build` 폴백**

compose 가 거슬리거나 한 서비스만 따로 빌드해야 할 때 `.env` 를 셰로 export 해서
직접 빌드도 가능. compose 와 달리 `docker build` 는 `.env` 를 자동으로 안 읽으니
인자를 명시:

```bash
set -a && . vision-infra/.env && set +a
docker build \
  --build-arg REGISTRY_URL --build-arg IMAGE_PREFIX --build-arg NODE_TAG \
  -t "$REGISTRY_URL/$IMAGE_PREFIX/vision:$VISION_TAG" \
  ../vision
docker push "$REGISTRY_URL/$IMAGE_PREFIX/vision:$VISION_TAG"
```

## 인증 / SSO (Auth)

세션은 videonizer 의 `/v1/auth/*` 가 책임합니다. 모드 스위치는 단일 환경변수:

| 환경변수 | 기본 | 효과 |
|---|---|---|
| `AUTH_DEV_MODE` | `true` | `/v1/auth/login` 이 IdP 호출 없이 즉시 `AUTH_DEV_USER_*` 로 세션 발급. 신규 dev 환경이 IdP 자격 없이도 로그인된 UI 를 띄움. |
| `AUTH_DEV_MODE` | `false` | OIDC implicit + form_post 로 외부 IdP 호출. `AUTH_ENTITY_ID` / `AUTH_CLIENT_ID` / `AUTH_CERT_PATH` 모두 필요. |
| `AUTH_JWT_SECRET` | `dev-only-jwt-secret-change-me` | 서비스 발급 HS256 JWT 의 서명 키. 운영 배포 전 반드시 강한 랜덤값으로 교체. |
| `AUTH_COOKIE_SECURE` | `false` | HTTPS 엣지 뒤에서는 반드시 `true`. plain-HTTP dev 에서만 `false`. |
| `AUTH_COOKIE_DOMAIN` | `""` | same-origin 운영은 빈 값. split-domain 이면 `.your-domain` 형태. |
| `VISION_REQUIRE_AUTH` (vision) | `false` | `true` 이면 vision 의 Next.js middleware 가 `/projects/*` 쿠키 부재 시 `/v1/auth/login` 으로 302. |

### IdP 어드민에 등록할 값 (redirect_uri)

외부 SSO 콘솔에서 등록하는 redirect_uri 는 **엣지 nginx 의 공개 URL** 입니다.
백엔드 컨테이너의 :8000 은 도커 네트워크 내부 전용이고 IdP 에 절대 노출되지
않습니다.

| 등록 항목 | 값 (표준 HTTPS 443 운영 기준) |
|---|---|
| client_id | `AUTH_CLIENT_ID` 값과 일치 (예: `videonizer`) |
| **redirect_uri (callback URL)** | `https://<운영-호스트>/v1/auth/callback` |
| response_type | `code id_token` |
| response_mode | `form_post` |
| scope | `openid profile` |

예) 운영 도메인이 `vision.example.com` 이면 IdP 에 등록할 redirect_uri 는
`https://vision.example.com/v1/auth/callback` 한 줄. 표준 443 이므로 포트는
생략합니다.

요청 흐름 (포트가 누구 책임인지 한눈에):

```
브라우저 ─(1) GET https://vision.example.com/v1/auth/login (:443)──▶ nginx
                                                                       │
nginx ─(2) 내부 프록시 http://videonizer:8000/v1/auth/login ───────▶ videonizer
                                                                       │
videonizer ─(3) X-Forwarded-Proto/Host 헤더로 redirect_uri 재구성
              = "https://vision.example.com/v1/auth/callback"
            ─(4) 302 → IdP, state=<원래 path> ──────────────────────▶ 브라우저

브라우저 ───────────────────────── IdP 자체 도메인:포트 (사용자 인증 화면) ─▶ IdP

IdP ─(5) form-POST id_token 을 위 redirect_uri 로 ─────────────────▶ nginx :443
                                                                       │
nginx ─(6) 내부 프록시 → videonizer:8000/v1/auth/callback ─────────────▶ videonizer
                                                                       │
videonizer ─(7) id_token 검증 → access_token 쿠키 set → 302 next ──────▶ 브라우저
```

운영 배포 체크리스트:

1. `AUTH_DEV_MODE=false` 로 설정했는지 확인 — 빠뜨리면 누구나 `dev_user` 로 로그인됨.
2. `AUTH_JWT_SECRET` 이 기본값이 아닌지 확인.
3. `/appdata/certs/vip/sso/{fullchain,privkey}.pem` 에 실제 TLS 인증서가 있는지
   확인. base compose 가 :ro + create_host_path:false 로 마운트하므로 누락 시
   compose-up 이 fail-fast (dev/prod 동일, self-signed 폴백 없음).
4. `/appdata/certs/vip/idp/saml-signing.pem` 에 IdP 서명 인증서가 있는지 확인 —
   이 파일이 videonizer 컨테이너의 `AUTH_CERT_PATH` (=`/run/secrets/idp/saml-signing.pem`)
   에 마운트되어 id_token RS256 검증에 쓰입니다.
5. `AUTH_COOKIE_SECURE=true` + `AUTH_COOKIE_DOMAIN` 가 운영 도메인과 일치하는지 확인.
6. IdP 어드민에 `https://<운영-호스트>/v1/auth/callback` 이 정확히 등록돼 있는지 확인 — 한 글자라도 다르면 IdP 가 callback 을 거절합니다.
7. `curl -skS https://<host>/v1/auth/me` 가 `{"authenticated":false,...}` 를 반환하는지 확인 (auth 라우터가 살아 있는지).

## 운영 배포 (khavipw01)

```bash
# 1. 사전 준비 (1회) — docker-compose.prod.yml 상단 주석 + 위 "사전 준비" 참고.
# 2. 운영 .env 는 /appdata/app/vision-infra/.env 에 chmod 600 으로 배치
#    (REGISTRY_URL, IMAGE_PREFIX, REGISTRY_USERNAME/PASSWORD,
#     각 *_TAG 핀, AUTH_DEV_MODE=false + AUTH_JWT_SECRET + 나머지 AUTH_* 포함).
# 3. 레지스트리 로그인 (1회):
#       docker login "$REGISTRY_URL" -u "$REGISTRY_USERNAME" -p "$REGISTRY_PASSWORD"
# 4. 인증서 배치 — base compose 가 세 경로를 전부 :ro 로 마운트.
#    누락 시 compose-up 이 fail-fast (create_host_path:false).
#       /appdata/certs/vip/sso/fullchain.pem    (edge nginx TLS)
#       /appdata/certs/vip/sso/privkey.pem      (edge nginx TLS)
#       /appdata/certs/vip/idp/saml-signing.pem (videonizer SSO id_token 검증)

cd /appdata/app/vision-infra
docker compose --env-file /appdata/app/vision-infra/.env \
  -f docker-compose.yml -f docker-compose.prod.yml pull
docker compose --env-file /appdata/app/vision-infra/.env \
  -f docker-compose.yml -f docker-compose.prod.yml up -d
```

### 스크립트로 빌드·배포

앱 코드가 바뀌었을 때 두 스크립트를 순서대로 실행합니다. 둘 다 `origin` 의
`main` 을 기준으로 하고 (다른 리모트면 `REMOTE=<이름>`), 인자로 `videonizer` /
`vision` 하나만 줄 수 있습니다.

```bash
# 1) 빌드 PC (../videonizer, ../vision 이 형제 폴더, docker login 완료)
#    두 앱 레포를 잠시 origin/main 으로 바꿔 → 운영용 이미지 빌드 → 레지스트리 푸시
#    → 끝나면(실패해도) 원래 브랜치로 되돌림. 브랜치에 합치거나 사내 미러로 push 하지 않음
scripts/build-push.sh

# 2) 운영 호스트 (이 레포, .env, docker login 완료)
#    이 레포를 origin/main 으로 checkout → 지금 이미지를 :prev-<시각> 으로 보관
#    → pull → videonizer·loadfiller·vision 재시작 → healthy 될 때까지 대기
#    → 엣지 nginx reload (새로 만든 컨테이너 주소를 다시 읽게 함. 안 하면 502)
scripts/deploy.sh
```

- 커밋하지 않은 변경이 있으면 아무것도 빌드·배포하지 않고 멈춥니다.
- `deploy.sh` 는 끝에 되돌리는 명령을 출력합니다. **출력된 순서대로 전부** 실행합니다: DB 를 배포 전 버전으로 내리기(`alembic downgrade <배포 전 버전>`) → 이전 이미지로 태그 되돌리기(`docker tag …:prev-<시각> …`) → `up -d` → nginx reload. DB 를 먼저 내리지 않으면 이전 videonizer 가 모르는 DB 버전이라 뜨지 않습니다.
- DB 를 내리면 이번 배포로 새로 생긴 테이블·컬럼에 저장된 내용은 사라집니다. 스키마가 바뀌는 배포 전에는 평소대로 백업합니다.
- 서비스가 뜨지 못하거나 4분 안에 healthy 가 되지 않으면 실패로 끝나고 같은 되돌리기 명령을 출력합니다.

## PHPI — 외부 모델 판정 이미지

외부 모델 서버가 판정한 이미지를 받아 진성/가성을 검수하고, 카테고리별 콘피던스
상·하한을 조정하고, 통계를 보는 기능이다. 화면은 `https://<host>/phpi` (vision),
API 는 `/v1/phpi/*` (videonizer) 이며 둘 다 기존 엣지 라우팅을 그대로 쓴다 —
nginx 변경은 없다.

| Var | 기본 | 동작 |
|---|---|---|
| `PHPI_INGEST_API_KEY` | (빈 값) | 외부 모델 서버가 `POST /v1/phpi/items` 에 `X-API-Key` 헤더로 보내는 공유 키. 비어 있으면 수신 API 는 항상 401. |
| `PHPI_RETENTION_DAYS` | `365` | 이 일수가 지난 판정 이미지(DB row + MinIO 이미지)는 검수 여부와 무관하게 자동 삭제. `0` = 삭제 안 함. |

**수신 켜기**

1. `.env` 에 `PHPI_INGEST_API_KEY` 를 설정한다 (`openssl rand -hex 32`).
2. `docker compose ... up -d videonizer` 로 videonizer 를 다시 띄운다.
3. 같은 키와 주소 `https://<host>/v1/phpi/items` 를 외부 서버 담당자에게 전달한다.
   요청 규격은 `videonizer/API_CONTRACT.md` §8 에 있다.

외부 서버는 엣지 nginx 의 443 포트로 들어온다. 운영 인증서가 사설 CA 라면 외부
서버가 그 CA 를 신뢰해야 한다. 엣지에는 IP 제한이 없으므로, 보낼 서버가 정해져
있다면 호스트 방화벽에서 그 서버만 허용하는 것을 권장한다.

**디스크**

이미지는 MinIO(`/appdata/storage/vision/minio`)의 `phpi/items/{yyyymmdd}/` 아래에
쌓인다. 하루 18,000 장 × 100KB 기준으로 하루 약 1.8GB, 보관 365 일이면 최대 약
660GB 다. 운영 전에 해당 디스크에 700GB 이상 여유가 있는지 확인한다. 보관 기간이
지난 데이터는 videonizer 가 1 시간마다 하루 단위로 지우며 되돌릴 수 없다.

## 서버 가동률 보정 (유휴 부하 필러)

서버가 한가할 때 CPU·메모리 사용률을 목표치까지 채워 호스트 가동률을 올리고,
가동률을 1 분마다 기록하는 `videonizer-loadfiller` 서비스다. videonizer 이미지를
그대로 쓰고 실행 명령만 다르므로 추가로 받을 이미지는 없다.

**켜기 / 끄기**

1. 스택을 올리면 `videonizer-loadfiller` 가 함께 뜬다. 기본은 **꺼짐** 이고,
   꺼져 있어도 가동률은 계속 기록한다.
2. 관리자 계정으로 `https://<host>/admin` → **서버 가동률** 탭에서 스위치를 켠다.
   5 초 안에 반영된다.
3. 같은 화면에서 CPU·메모리 목표치(50~80%, 기본 75%)를 바꾸고, 최근 24 시간 /
   7 일 가동률 기록을 본다. 기록은 "실제 사용"과 "필러"가 구분되어 있고, 7 일이
   지난 기록은 자동으로 지워진다.

화면에 접속할 수 없을 때 급히 끄려면 컨테이너를 멈춘다. 채운 CPU·메모리는 즉시
반납된다 (가동률 기록도 함께 멈춘다).

```bash
docker compose -f docker-compose.yml -f docker-compose.prod.yml stop videonizer-loadfiller
```

**실제 작업에 영향을 주지 않는 방식**

- 목표치는 "실제 사용 + 필러"의 합이다. 실제 사용이 늘면 필러가 그만큼 줄고,
  실제 사용이 목표를 넘으면 필러는 0 이 된다.
- 컨테이너가 최저 CPU 우선순위(`cpu_shares: 2`)로 돌아서, 다른 서비스가 CPU 를
  쓰려 하면 커널이 필러를 먼저 밀어낸다. **이 설정은 지우면 안 된다** — 없으면
  무거운 작업이 시작될 때 몇 초간 느려진다. 시작 로그에
  `loadfiller.cpu_weight_not_minimal` 경고가 보이면 이 설정이 빠진 것이다.
- 메모리는 호스트 여유 메모리를 항상 `LOADFILLER_MEM_FLOOR_MB` (기본 4096MB)
  이상 남기고, 메모리가 부족해지면 커널이 필러부터 종료한다 (`oom_score_adj`).
- DB 에서 설정을 20 초 넘게 확인하지 못하면 스스로 꺼진다.

**알아둘 점**

- 가동률은 **호스트 전체** 기준이다. 메모리 사용률은 `1 − MemAvailable/MemTotal`
  로 계산하므로 페이지 캐시는 "사용"으로 치지 않는다. 사내 모니터링이 다른
  기준(예: 캐시 포함)이라면 화면 수치와 차이가 날 수 있다.
- 필러가 채운 메모리만큼 OS 페이지 캐시가 줄어든다. 디스크 읽기가 많은 작업이
  느려진다면 메모리 목표치를 낮춘다.
- 물리 코어·캐시·전력은 여전히 공유한다. 하이퍼스레딩 환경에서는 CPU 를 꽉 채워
  쓰는 작업이 소폭 느려질 수 있고, 전력 사용량과 발열은 가동률만큼 늘어난다.
- 운영 한도(`docker-compose.prod.yml` 의 `cpus: "13"` / `memory: 24G`)는
  16 vCPU / 31Gi 호스트 기준 안전장치다. 호스트 사양이 바뀌면 같이 조정한다.

## GPU 서버 (학습 · 추론 워커)

모델 학습과 추론은 이 스택이 아니라 **별도 GPU 서버(Windows)** 에서 돈다. GPU
서버에는 `videonizer` 레포의 `gpu_worker` 를 Python 으로 설치해 띄우고, 그 워커가
이 스택의 API 를 몇 초마다 조회해서 작업을 받아 간다. 이 스택에 추가되는 서비스나
이미지는 없고, nginx 변경도 없다.

| Var | 기본 | 동작 |
|---|---|---|
| `GPU_WORKER_API_KEY` | (빈 값) | 워커가 `/v1/gpu/worker/*` 에 `X-API-Key` 헤더로 보내는 공유 키. 비어 있으면 워커가 붙을 수 없다 (학습 요청은 받아서 큐에 쌓아 둔다). |

**워커 붙이기**

1. `.env` 에 `GPU_WORKER_API_KEY` 를 설정한다 (`openssl rand -hex 32`).
2. `docker compose ... up -d videonizer` 로 videonizer 를 다시 띄운다.
3. GPU 서버에 워커를 설치하고 같은 키와 주소 `https://<host>` 를 넣어 실행한다.
   설치·환경 변수는 `videonizer/README.md` 의 "GPU 워커" 절에 있다.
4. 붙었는지는 `GET /v1/gpu/status` 의 `workers[].alive` 로 확인한다.

**네트워크**

- GPU 서버에서 이 호스트의 **443 으로 나가는 연결만** 있으면 된다. GPU 서버로
  들어오는 포트, Postgres·MinIO 접근, 그 계정은 필요 없다.
- 운영 인증서가 사설 CA 라면 워커의 `GPU_WORKER_CA_BUNDLE` 에 그 CA 를 지정한다.
- 엣지에는 IP 제한이 없다. GPU 서버 주소가 정해져 있다면 호스트 방화벽에서
  `/v1/gpu/worker/` 호출을 그 서버로 제한하는 것을 권장한다.
- 워커는 체크포인트·가중치(수백 MB)를 엣지를 거쳐 올린다. `nginx/nginx.conf` 의
  `client_max_body_size 2g` 와 3600 초 타임아웃을 낮추면 학습이 깨진다.

**데이터가 있는 곳**

- 작업 큐와 모델 목록은 Postgres, 모델 가중치·학습 체크포인트는 MinIO
  (`/appdata/storage/vision/minio` 의 `models/`, `projects/*/gpu-jobs/`) 에 있다.
  기존 백업에 그대로 포함된다.
- GPU 서버에는 캐시만 있다. GPU 서버를 교체해도 모델은 잃지 않는다.
- 모델 하나는 구조에 따라 약 6~120MB 이고, 진행 중인 학습마다 그 3 배쯤 되는
  체크포인트가 하나 더 있다. 모델은 누가 지우기 전까지 남는다.

**GPU 서버가 꺼져 있으면** 학습·추론 요청은 큐에서 기다리고 나머지 기능은 그대로
동작한다. 워커가 응답 없이 90 초가 지나면 돌던 작업은 큐로 돌아가고, 워커가 다시
붙으면 마지막 체크포인트에서 이어 간다.

**GPU 유휴 채우기** 는 위의 `videonizer-loadfiller` 와 별개다. 그 서비스는 이
호스트의 CPU·메모리를, GPU 채우기는 GPU 서버의 GPU 를 채운다. 관리자가
`PATCH /v1/gpu/filler` 로 따로 켠다 (기본 꺼짐).

## 외부 클라이언트 직접 접근 (Postgres / MinIO)

운영(prod)에서는 `docker-compose.prod.yml` 이 호스트 포트 **5432
(postgres)**, **9000 / 9001 (minio S3 API / 콘솔)** 을 `0.0.0.0` 으로
바인드합니다. 엣지 nginx 가 앞에 끼지 않는 다이렉트 노출이므로 호스트
방화벽에서 source-IP 화이트리스트를 반드시 적용한 뒤 사용하세요.

분석 / 점검용으로는 superuser(`POSTGRES_USER`) 가 아니라 read-only
역할 **`videonizer_ro`** 를 발급해 쓰세요. 역할은 `.env` 의
`VIDEONIZER_RO_PASSWORD` 가 채워진 상태에서 pgdata 가 비어 있는
첫 부팅 시 `db/init/02-readonly-role.sh` 가 자동 생성합니다.

자세한 절차(방화벽 / TLS / 백업 우선 / pgdata 재초기화 절차 /
연결 예시 / 비밀번호 로테이션)는 `docs/external-access.md` 참고.

## CI/CD

앱 레포(`vision`, `videonizer`)는 `.github/workflows/build.yml` 에서
이 레포의 `reusable-build-push.yml` 을 호출하기만 하면 됩니다.
이미지 빌드 → 레지스트리 푸시 → 매니페스트 태깅이 한 곳에서 관리되어
파이프라인 드리프트가 발생하지 않습니다.

GitHub 설정 (조직 레벨 권장 — 두 앱 레포 공유):

- **vars**: `REGISTRY_URL`, `IMAGE_PREFIX` (+ 선택: `NODE_TAG`,
  `PYTHON_TAG`, `FFMPEG_TAG`)
- **secrets**: `REGISTRY_USERNAME`, `REGISTRY_PASSWORD`

`reusable-build-push.yml` 이 push 단계에서 `vars.REGISTRY_URL`/`IMAGE_PREFIX`
가 비어있으면 즉시 실패하므로 설정 누락이 무음으로 흘러가지 않습니다.

## 향후 확장 (K8s 등)

이 레포의 핵심 목적은 **compose 기반 운영** 의 단일 기준점을 두는 것.
K8s 이행은 핵심 목적은 아니지만, compose 작성 시 아래 원칙을 지키면
나중에 매니페스트 변환 비용이 작아지는 부수 효과가 있어서 그대로
따르고 있음. 자세한 내용은 `docs/architecture.md` 의 "Future
expansion" 절 참고.

1. 모든 볼륨은 named volume (PVC 1:1 매핑 가능)
2. 모든 설정은 env var (ConfigMap/Secret 으로 직행 — `AUTH_JWT_SECRET` 은 Secret)
3. 모든 서비스에 healthcheck (readiness/liveness probe 로 전환)
4. 서비스 간 통신은 항상 서비스 이름 기반 (ClusterIP 동일 모델)
5. host network/host port 바인딩 없음 (엣지 nginx 만 80/443 바인딩 → Ingress 로 전환)
