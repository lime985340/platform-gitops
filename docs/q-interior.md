# Q 인테리어 운영 연결

## 구조

기준일: 2026-12-11. 배포 경로는 GitHub Actions·GHCR·GitOps·Argo CD 구성 기준입니다.

- `q-interior-api`: Spring Boot + Kotlin API, Container Registry 이미지.
- `q-interior-client`: KMP·Compose 웹·Android·iOS, 웹만 컨테이너 이미지.
- 본 저장소: 웹·API 이미지 배포 CI, Kubernetes overlay, 런타임 시크릿 sealing.
- 모바일 서명·Firebase App Distribution: `q-interior-client` 저장소의 CI.

```mermaid
flowchart LR
  ApiMain[API main CI] --> ApiDev[GHCR dev SHA 이미지]
  ApiDev --> ApiDevTarget[선택된 클러스터 API dev overlay · 기본 OCI]
  ApiRelease[API release tag] --> ApiProd[선택된 클러스터 API prod PR · 기본 OCI]
  Client[Client web CI] --> Web[GHCR 웹 이미지]
  Web --> WebTarget[선택된 클러스터 web overlay · 기본 OCI]
  ApiDevTarget --> OciRoot[OCI Argo CD root · OCI 경로만 감시]
  ApiDevTarget --> OnpremRoot[onprem Argo CD root · onprem 경로만 감시]
  ApiProd --> OciRoot
  ApiProd --> OnpremRoot
  WebTarget --> OciRoot
  WebTarget --> OnpremRoot
  Client[`q-interior-client` CI] --> Mobile[수동 Android/iOS 빌드 · 서명]
  Mobile --> Firebase[Firebase App Distribution]
```

Firebase는 tester 배포입니다. Play Store/App Store 정식 출시는 별도 흐름이며 현재 구현했다고 간주하지 않습니다. Argo CD는 Kubernetes의 웹·API만 동기화하고 모바일 앱 배포에는 관여하지 않습니다. 앱은 소스 저장소 CI가 해당 commit을 직접 빌드·서명해 Firebase에 배포합니다.

## 운영 경로

API 공개 경로는 `/saerom/api/v1`, 서버 내부 경로는 `/api/v1`입니다. 웹 공개 경로는 `/saerom/`입니다. Traefik이 `/saerom`을 제거하고 각 서비스로 보냅니다. Cookie path는 공개 API 경로와 일치합니다.

overlay는 `clusters/oci-osaka/workloads/q-interior/{api,web}/environments/{dev,prod}`와 `clusters/onprem/workloads/q-interior/{api,web}/environments/{dev,prod}`에 있습니다. OCI Argo CD root는 OCI 경로만, onprem root는 onprem 경로만 자동 발견합니다. GitHub Actions의 `workflow_dispatch`에는 `target_cluster` 선택이 있으며 기본값은 `oci-osaka`입니다. main의 자동 dev 배포와 기본 release 운영 배포는 모두 OCI를 갱신합니다. onprem 배포가 필요하면 해당 실행에서 `onprem`을 선택합니다. API와 웹은 같은 규칙을 씁니다.

리소스 base의 replicas 기본값은 **0**이며, 활성 overlay는 배포 CI가 replicas를 1로 설정합니다. 두 클러스터는 독립된 overlays를 가지며, 한 클러스터의 CI 변경은 다른 클러스터의 앱 버전을 바꾸지 않습니다. 기존 배포는 각 클러스터의 overlay가 계속 관리합니다.

## 본 저장소에 설정할 변수

실제 값을 문서나 채팅에 넣지 않습니다. 아래는 이름과 전달 계약입니다.

| 이름 | 형태 | 사용처 |
| --- | --- | --- |
| Secret Manager bundle `q-interior-api-dev`: `Q_INTERIOR_API_DEV_ENV` | File | dev DB·SMTP·가입 설정을 `q-interior-db-secret`으로 봉인 |
| Secret Manager bundle `q-interior-api-dev`: `Q_INTERIOR_API_DEV_PUBLICDATA_ENV` | File, optional | NTS·KISCON 키를 `q-interior-publicdata-secret`으로 봉인하고 dev API 환경변수로 전달 |
| Secret Manager bundle `q-interior-api-prod`: `Q_INTERIOR_API_PROD_ENV` | File | prod DB·SMTP·가입 설정을 `q-interior-db-secret`으로 봉인 |
| Secret Manager bundle `q-interior-api-prod`: `Q_INTERIOR_API_PROD_PUBLICDATA_ENV` | File, optional | prod 공공데이터 키용; dev 설정과 별개로 승인 후 등록 |
| 기존 `SEALED_SECRETS_CERT` | File | Sealed Secrets 공개 인증서 |
| 기존 `GITLAB_REGISTRY_USERNAME/TOKEN`, `GHCR_READ_USERNAME/TOKEN` | masked/protected | 컨테이너 이미지 저장소 읽기용 registry secret |

DB env 파일 필수 항목은 `SPRING_DATASOURCE_URL`, `SPRING_DATASOURCE_USERNAME`, `SPRING_DATASOURCE_PASSWORD`입니다. 공공데이터 파일은 API 키별 환경변수(`DATA_GO_KR_NTS_SERVICE_KEY`, `DATA_GO_KR_KISCON_SERVICE_KEY`)를 담으며 dev에서는 같은 포털 인증키를 두 변수에 지정할 수 있습니다. URL은 JDBC 형식과 SSL 검증을 사용합니다. 실제 env 파일은 Git에 들어가지 않고, 생성된 SealedSecret만 GitOps로 전달됩니다. 공공데이터 키가 있어도 해당 연동 기능 플래그가 꺼져 있으면 외부 API 호출은 시작되지 않습니다.

기존 onprem 배포 경로는 선택한 환경 File에서 `SPRING_DATASOURCE_URL`의 Neon 호스트를 추출해 Cilium DNS·5432 egress 정책을 갱신합니다. GitHub OCI 개발 배포 경로는 이 onprem 정책을 수정하지 않습니다.

## 클라이언트 프로젝트 모바일 변수

아래 값은 GitLab의 `q-interior-client` 프로젝트 CI/CD 변수에만 둡니다. dev Firebase 배포 환경(`q-interior-mobile-dev`) 및 protected `main`으로 scope를 제한합니다. signing/Firebase 비밀값을 GitOps 프로젝트나 그룹 공통 변수에 등록하지 않습니다.

| 이름 | 형태 | 사용처 |
| --- | --- | --- |
| `Q_INTERIOR_API_URL` | 공개 설정, protected | 앱 번들에 포함되는 API URL, `/saerom/api/v1` 포함 |
| `Q_INTERIOR_ANDROID_KEYSTORE` | File, protected | Android signing keystore |
| `Q_INTERIOR_ANDROID_STORE_PASSWORD`, `Q_INTERIOR_ANDROID_KEY_ALIAS`, `Q_INTERIOR_ANDROID_KEY_PASSWORD` | masked/protected | Android signing credentials |
| `Q_INTERIOR_FIREBASE_CREDENTIALS` | File, protected | 제한된 App Distribution 권한의 서비스 계정 JSON |
| `Q_INTERIOR_FIREBASE_ANDROID_APP_ID`, `Q_INTERIOR_FIREBASE_IOS_APP_ID` | 일반 설정, protected | Firebase에 등록된 앱 ID |
| `Q_INTERIOR_FIREBASE_GROUPS` | 일반 설정, protected | tester group alias |
| `Q_INTERIOR_IOS_P12`, `Q_INTERIOR_IOS_PROFILE`, `Q_INTERIOR_IOS_EXPORT_OPTIONS` | File, protected | iOS 인증서·provisioning profile·export options |
| `Q_INTERIOR_IOS_P12_PASSWORD` | masked/protected | P12 비밀번호 |
| `Q_INTERIOR_IOS_TEAM_ID` | 일반 설정, protected | Apple Developer 팀 |

## 기존 GitLab 배포 경로

아래 단계는 현재 GitHub Actions 배포와 별개인 legacy onprem 경로입니다.

1. 그룹에 두 소스 저장소를 생성하고 `main`을 보호합니다. 서명 변수가 있는 모바일 배포 job은 클라이언트 저장소의 보호된 기본 브랜치에서만 실행합니다.
2. 본 저장소 CI include와 downstream 입력 기능을 먼저 병합합니다. 소스 CI는 해당 템플릿이 main에 있어야 시작할 수 있습니다.
3. 소스 파이프라인은 `main` 또는 `vX.Y.Z` 태그에서 이미지를 빌드한 뒤 정확한 commit SHA를 typed input으로 전달합니다. GitOps는 그 SHA를 이미지 태그로만 사용하며 private 소스 저장소를 clone하지 않으므로, 이 읽기 작업을 위해 `platform-gitops`를 `q-interior-client` allowlist에 추가할 필요가 없습니다.
4. 소스 프로젝트의 웹/API multi-project trigger와 실행 사용자의 GitOps pipeline 권한을 확인하고, 본 프로젝트의 CI_JOB_TOKEN repository push 기능이 켜져 있는지 확인합니다. GitOps 배포 job은 GitOps 저장소 안에서 배포 MR을 생성합니다. 모바일 job은 이 downstream 경로를 사용하지 않습니다.
5. Registry read token이 새 API·Client 이미지도 읽을 수 있는지 확인합니다. 기존 토큰 값은 코드로 복사하지 않습니다.
6. 런타임 API·Neon·Sealed Secrets 변수를 본 저장소에 설정합니다. 이들은 Kubernetes 런타임 전용이며 앱 서명 변수는 넣지 않습니다.
7. main 이미지 빌드가 성공한 뒤 deploy downstream이 만드는 MR을 검토·병합합니다. prod는 동일 SHA에 대한 `vX.Y.Z` 승격 이미지로 배포합니다.
8. 모바일 배포를 시작하기 전에 클라이언트 프로젝트에 필요한 protected CI/CD 변수와 Firebase 앱·tester group을 설정합니다. iOS는 클라이언트 프로젝트에서 접근 가능한 전용 macOS Runner가 추가로 필요합니다.

원격 변수 생성·권한 변경·production 배포는 이 로컬 작업에서 수행하지 않았습니다. GitLab 저장소가 public인 기존 운영 형태를 새 소스 저장소에 자동 적용하지 않습니다.

## 회원 인증 메일 설정

API env File에는 `Q_INTERIOR_SMTP_HOST`, `Q_INTERIOR_SMTP_USERNAME`, `Q_INTERIOR_SMTP_PASSWORD`, `Q_INTERIOR_MAIL_FROM`, `Q_INTERIOR_PUBLIC_WEB_URL`을 설정합니다. 가입 공개가 필요할 때만 `Q_INTERIOR_REGISTRATION_ENABLED=true`를 지정합니다. 실제 값은 Git에 올리지 않고 GCP Secret Manager의 `q-interior-api-dev` 또는 `q-interior-api-prod` bundle의 `Q_INTERIOR_API_DEV_ENV` / `Q_INTERIOR_API_PROD_ENV` 파일에 둡니다. 재봉인 스크립트는 파일 전체를 API의 `q-interior-db-secret`으로 봉인하고 Deployment가 `envFrom`으로 불러옵니다.

Secret 재봉인 workflow scope는 `q-interior-dev`(onprem), `oci-q-interior-dev`(OCI), `q-interior-prod`(onprem), `oci-q-interior-prod`(OCI)로 구분합니다. OCI scope는 전용 branch에서 실행하고 OCI Sealed Secrets 공개 인증서를 입력합니다. 이미지를 pull하는 Secret도 함께 재봉인하므로 `GHCR_READ_USERNAME`과 `GHCR_READ_TOKEN`이 필요합니다. 생성된 GitOps 변경은 검토 후 병합합니다.

각 cluster API Deployment는 `q-interior-db-secret`을 `envFrom`으로 주입합니다. 현재 커밋된 OCI API SealedSecret에는 datasource 키만 보이며, SMTP 설정은 아직 런타임에서 확인되지 않았습니다. dev/prod 환경별 bundle을 확인할 수 있는 권한 경로에서 필요한 값을 넣고 해당 OCI scope를 재봉인해야 합니다. `Q_INTERIOR_REGISTRATION_ENABLED` 기본값은 false입니다.

SMTP는 587 STARTTLS와 SMTP 인증을 필수로 하고 서버 인증서 hostname을 검증합니다. 애플리케이션은 호스트, 사용자명, 비밀번호, 발신 주소, HTTPS 공개 웹 URL이 모두 있어야 메일 발송 설정을 유효하다고 판단합니다. 인증 링크 토큰은 URL fragment `#verify=`에 담고, 웹은 읽은 뒤 주소에서 제거해 `/auth/email/verify`로 인증합니다.

onprem에는 SMTP 호스트 DNS와 TCP 587을 제한하는 Cilium egress policy가 있습니다. GitHub Secret 재봉인 workflow는 환경 bundle의 `Q_INTERIOR_SMTP_HOST`를 읽어 해당 onprem policy의 허용 host를 갱신합니다. 값이 없으면 placeholder가 유지됩니다. OCI 경로에는 이 저장소에서 관리하는 SMTP egress policy가 없으므로 OCI node/VCN egress에서 같은 호스트의 TCP 587 연결을 허용하는지 별도로 확인해야 합니다. Secret 값만으로는 외부 SMTP 전달 성공이 보장되지 않습니다.

가입은 계정과 인증 challenge를 먼저 저장한 다음 메일을 발송합니다. 발송 실패 시에도 계정은 미인증으로 남고 재전송 API를 사용할 수 있지만, durable outbox나 자동 retry는 없습니다. 운영 로그에는 토큰·메일 본문·SMTP 비밀번호를 기록하지 않습니다.

`Q_INTERIOR_REGISTRATION_ENABLED`는 기본 false입니다. 현재 동의 문서는 검토용 초안이므로 정식 문서 확정·메일 실수신 테스트·가입/로그인 abuse 방어·발송 실패 모니터링을 완료하기 전에 운영 가입을 활성화하지 않습니다. `local` 프로필과 개발용 메일함은 운영 manifest에 사용하지 않습니다.

## 모바일 Runner 준비

Android job은 클라이언트 CI의 Android SDK 35 이미지·Java 17·Node/Firebase CLI를 사용합니다. 서명 key가 없으면 unsigned 앱을 배포하는 대신 job이 실패합니다. APK artifact나 signing key를 공개 pipeline artifact로 올리지 않습니다.

iOS는 클라이언트 프로젝트에서 사용할 수 있는 `macos`, `q-interior` 태그의 전용 macOS Runner가 필요합니다. Java 17, Xcode, XcodeGen, Node/npm을 준비하고 Firebase CLI는 job이 설치합니다. 보호되지 않은 ref가 이 Runner와 signing 변수를 사용하지 못하게 설정합니다. 임시 keychain·profile은 job 종료 시 제거합니다. 이미 설치된 동일 profile을 덮어쓰지 않습니다. 최초 IPA 실빌드·서명·Firebase 수신 테스트는 해당 Runner에서 별도 확인해야 합니다.

`distribute_android`·`distribute_ios`는 클라이언트 CI의 수동 작업이며 해당 pipeline checkout의 commit을 직접 빌드합니다. 두 job은 현재 dev Firebase 배포만 수행하고 GitOps pipeline을 호출하지 않습니다.

## 검증·미완료

새 YAML·shell·Kustomize 렌더링과 API/웹 빌드는 로컬 검증 대상으로 삼습니다. 실제 GitLab pipeline, registry push, Argo sync, Neon 연결, APK/IPA 서명, Firebase 업로드는 계정·변수·Runner 준비 뒤 확인해야 합니다.

현재 API는 초기 회원·웹 세션·초안 기능만 제공합니다. 이메일 인증·약관 동의·역할 검증·계약·결제 등의 출시 필수 기능이 미완료이므로 운영 ingress와 secret 준비가 곧 서비스 출시를 의미하지 않습니다.

참고: [Firebase CLI tester 배포](https://firebase.google.com/docs/app-distribution/android/distribute-cli), [GitLab downstream pipelines](https://docs.gitlab.com/ci/pipelines/downstream_pipelines/).
