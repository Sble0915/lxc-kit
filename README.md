# 📦 lxc-kit

![Bash](https://img.shields.io/badge/Shell-Bash-4EAA25?style=flat-square&logo=gnu-bash&logoColor=white)
![Ubuntu](https://img.shields.io/badge/OS-Ubuntu-E95420?style=flat-square&logo=ubuntu&logoColor=white)
![LXC](https://img.shields.io/badge/Container-LXC-333333?style=flat-square&logo=linuxcontainers&logoColor=white)
![License](https://img.shields.io/badge/License-MIT-blue?style=flat-square)

**`lxckit.sh`**는 Ubuntu 호스트 환경에서 별도의 관리 데몬(LXD/Incus 등) 없이 **순수 LXC 컨테이너**와 **UFW/iptables NAT 포트포워딩**을 한 번에 관리할 수 있는 단일 Bash CLI 도구입니다.

비특권(Unprivileged) LXC 초기 환경 구성부터 고정 IP·DNS 설정, SSH 부트스트래핑, NAT 포트포워딩, 컨테이너 삭제 시 방화벽 규칙 일괄 정리까지 반복 작업을 안전하게 자동화합니다.

---

## 💡 Why `lxc-kit`?

* **No Daemon, Zero Dependency:** 무거운 추가 데몬이나 Snap 패키지 없이 Ubuntu 기본 `lxc`와 `ufw`만으로 동작하는 단일 스크립트입니다.
* **UFW와 완벽한 통합:** `iptables`를 직접 조작해 UFW와 충돌하거나 재부팅 시 규칙이 사라지는 문제를 막기 위해 `/etc/ufw/before.rules`와 `ufw route`를 태그 기반으로 안전하게 관리합니다.
* **최신 Ubuntu 비특권 LXC 트러블슈팅 내장:** 최신 Ubuntu(24.04 / 26.04)에서 흔히 발생하는 AppArmor 네임스페이스 권한 오류, `netplan` 고정 IP 덮어쓰기, 세션 종료 시 컨테이너 중단 문제를 자동으로 해결합니다.

---

## ✨ 주요 기능

| 기능 | 설명 |
| :--- | :--- |
| **🛠️ 비특권 환경 자동 구성** | 최초 실행 시 `subuid`/`subgid`, `default.conf`(AppArmor `unconfined` 포함), `lxc-usernet`, 디렉터리 권한, `linger`를 자동 점검·생성 |
| **📊 상태 대시보드** | 모든 컨테이너의 상태(`RUNNING`/`STOPPED`), 자동 시작 여부, 내부 IP, 연결된 외부 포트를 표로 한눈에 조회 |
| **🚀 원클릭 컨테이너 생성** | Ubuntu 버전 선택(26.04 / 24.04 / 22.04 / 직접 입력), `root` 비밀번호 설정, 내부 고정 IP 자동 할당 |
| **🌐 고정 IP & DNS 자동화** | 컨테이너 내부 `netplan`(`10-lxc.yaml`)에 고정 IP·게이트웨이·DNS(`1.1.1.1`, `8.8.8.8`)를 자동 기록하고 호스트 `lxcbr0` 포워딩/UFW 규칙 보장 |
| **⚙️ 초기 셋업 개별 선택** | 생성 시 **① `openssh-server` 설치**, **② 기본 `ubuntu` 계정 완전 삭제**, **③ 자동 시작(`lxc.start.auto = 1`) 및 재시작**을 각각 선택 가능 (기본값: `Y`) |
| **🔀 NAT 포트포워딩 관리** | 단일 포트(`222 -> 22`) 및 포트 범위(`62101:62103`), 프로토콜(`TCP` / `UDP` / `BOTH`) 지정, **포트 개별 삭제** 지원 |
| **🧹 깔끔한 일괄 삭제** | 컨테이너 삭제 시 `iptables` comment 태그를 추적해 해당 컨테이너에 속한 NAT/UFW 규칙만 정확히 함께 제거 |
| **⚡ 백그라운드 유지 & 독립 접속** | `systemd-run` 기반 독립 구동으로 스크립트/SSH 종료 후에도 컨테이너 유지, 셸 접속 시 `exec lxc-attach`로 스크립트를 종료하며 독립 세션으로 전환 |

---

## 🔐 권한 분기 구조

`lxckit.sh`는 **실행한 계정의 권한을 자동으로 감지**하여 비특권(Unprivileged) 컨테이너와 특권(Privileged) 컨테이너 환경을 모두 지원합니다.

| 실행 방식 | LXC 컨테이너 제어 계정 | 시스템/방화벽(UFW · NAT) 제어 |
| :--- | :--- | :--- |
| `sudo ./lxckit.sh` (일반 계정에서 실행, **권장**) | **실행한 일반 계정** (`SUDO_USER` 유지) | `root` (즉시 적용) |
| `./lxckit.sh` (`root` 계정에서 직접 실행) | **`root`** | `root` (즉시 적용) |
| `./lxckit.sh` (일반 계정에서 직접 실행) | **현재 실행 계정** | 필요 시 `sudo` 또는 `su` 권한 요청 |

---

## 🛡️ 안전장치 및 자동 보강

* **고유 태그 기반 규칙 관리:** NAT 규칙(`-m comment --comment "lxc:<이름>:<프로토콜>:<포트>"`)과 UFW 규칙(`comment`)에 동일한 식별자를 기록하므로, 포트 개별 삭제나 컨테이너 삭제 시 다른 컨테이너의 네트워크 규칙을 건드리지 않습니다.
* **자동 백업 및 롤백:** `/etc/ufw/before.rules` 수정 직전 `/etc/ufw/before.rules.lxckit.bak`에 백업을 생성하며, UFW 재적용 중 오류가 발생하면 즉시 이전 설정으로 자동 복구합니다.
* **컨테이너 생존 보장:** 비특권 계정의 `loginctl enable-linger`를 활성화하고 `systemd-run --user --scope -p "Delegate=yes"`(폴백: `setsid`)로 컨테이너를 시작해 스크립트 종료나 SSH 로그아웃 후에도 컨테이너와 내부 작업(`screen` 등)이 유지됩니다.

---

## 📋 사전 요구 사항

* Ubuntu 호스트 (UFW 및 `lxcbr0` 브리지 활성화 상태)
* `lxc` 및 `lxc-templates` 패키지 설치
  ```bash
  sudo apt update && sudo apt install -y lxc lxc-templates