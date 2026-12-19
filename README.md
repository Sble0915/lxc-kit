# 📦 lxcset

![Bash](https://img.shields.io/badge/Shell-Bash-4EAA25?style=flat-square&logo=gnu-bash&logoColor=white)
![Ubuntu](https://img.shields.io/badge/OS-Ubuntu-E95420?style=flat-square&logo=ubuntu&logoColor=white)
![LXC](https://img.shields.io/badge/Container-LXC-333333?style=flat-square&logo=linuxcontainers&logoColor=white)
![License](https://img.shields.io/badge/License-MIT-blue?style=flat-square)

**`lxcset.sh`**는 Ubuntu 호스트 환경에서 **LXC 컨테이너 생성·삭제·전원 제어**와 **UFW/iptables NAT 포트포워딩**을 한 번에 관리할 수 있는 대화형 CLI 관리 도구입니다.

매번 컨테이너를 만들 때마다 수동으로 고정 IP를 잡고, `openssh-server`를 설치하고, `/etc/ufw/before.rules`와 UFW 라우팅 규칙을 편집하던 반복 작업을 안전하게 자동화합니다.

---

## ✨ 주요 기능

| 기능 | 설명 |
| :--- | :--- |
| **📊 상태 대시보드** | 모든 컨테이너의 상태(`RUNNING`/`STOPPED`), 자동 시작 여부, 내부 IP, 연결된 외부 포트를 표로 한눈에 조회 |
| **🚀 원클릭 컨테이너 생성** | Ubuntu 버전 선택(26.04 / 24.04 / 22.04 / 직접 입력), **내부 고정 IP 자동 할당**, `root` 비밀번호 설정 지원 |
| **⚙️ 초기 셋업 자동화** | 생성 시 `openssh-server` 설치, 기본 `ubuntu` 계정 및 잔여 파일 완전 삭제, `lxc.start.auto = 1` 적용 후 자동 재시작 |
| **🌐 NAT 포트포워딩 관리** | 단일 포트(`222 -> 22`) 및 포트 범위(`62101:62103`), 프로토콜(`TCP` / `UDP` / `BOTH`) 지정, **포트 개별 삭제** 지원 |
| **🧹 깔끔한 일괄 삭제** | 컨테이너 삭제 시 `iptables` comment 태그를 추적해 해당 컨테이너에 속한 NAT/UFW 규칙만 정확히 함께 제거 |
| **⚡ 전원 제어 및 즉시 접속** | 메뉴에서 컨테이너 시작/중지/강제 중지/재시작 및 `lxc-attach` 즉시 셸 진입 |

---

## 🔐 권한 분기 구조

`lxcset.sh`는 **실행한 계정의 권한을 자동으로 감지**하여 비특권(Unprivileged) 컨테이너와 특권(Privileged) 컨테이너 환경을 모두 지원합니다.

| 실행 방식 | LXC 컨테이너 제어 계정 | 방화벽(UFW / NAT) 제어 |
| :--- | :--- | :--- |
| `sudo ./lxcset.sh` (`project` 계정에서 실행) | **`project`** (`SUDO_USER` 자동 유지) | `root` (즉시 적용) |
| `./lxcset.sh` (`root` 계정에서 직접 실행) | **`root`** | `root` (즉시 적용) |
| `./lxcset.sh` (일반 계정에서 직접 실행) | **현재 실행 계정** | 필요 시 `sudo` 또는 `su` 권한 요청 |

---

## 🛡️ 안전장치

* **고유 태그 기반 규칙 관리:** NAT 규칙(`-m comment --comment "lxc:<이름>:<프로토콜>:<포트>"`)과 UFW 규칙(`comment`)에 동일한 식별자를 기록하므로, 포트 개별 삭제나 컨테이너 삭제 시 다른 컨테이너의 네트워크 규칙을 건드리지 않습니다.
* **자동 백업 및 롤백:** `/etc/ufw/before.rules`를 수정하기 직전 `/etc/ufw/before.rules.lxcset.bak`에 백업을 생성하며, UFW 재적용 중 오류가 발생하면 즉시 이전 설정으로 자동 복구합니다.

---

## 📋 사전 요구 사항

* Ubuntu 호스트 (UFW 및 LXC 설치 완료 상태)
* `lxcbr0` 가상 브리지 활성화 (`lxc-net`)
* 비특권 컨테이너 사용 시 해당 계정의 `subuid`/`subgid`, `/etc/lxc/lxc-usernet` 설정 완료 상태

---

## 🚀 설치 및 실행

```bash
git clone [https://github.com/](https://github.com/)<your-username>/lxcset.git
cd lxcset
chmod +x lxcset.sh