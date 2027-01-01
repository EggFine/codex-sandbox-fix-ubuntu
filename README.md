# Codex Sandbox Fix · Ubuntu 24.04 LTS

修复 Codex CLI 在 Ubuntu 24.04 上执行本地命令时遇到的 Bubblewrap 权限错误。

```text
bwrap: loopback: Failed RTM_NEWADDR: Operation not permitted
```

**Ubuntu 24.04 only.** Tests the sandbox as the actual Codex user, installs Ubuntu's Bubblewrap package when needed, and loads the packaged AppArmor profile only if the test still fails. No global security switches or model calls.

## 快速使用

适用于 Ubuntu 24.04 物理机和虚拟机。需要 Bash、curl 和已安装的 Codex CLI。修复需要管理员权限，沙箱测试始终以普通用户运行。脚本不依赖 Noop。

### 只检测

用平时运行 Codex 的普通用户执行。不会安装软件包或加载 AppArmor 规则。

```bash
curl -fsSL https://raw.githubusercontent.com/EggFine/codex-sandbox-fix-ubuntu/v1.0.0/fix.sh | bash -s -- --check
```

看到 `PASS` 就可以停止。若出现上面的错误，按下方身份选择一条修复命令。

### 当前用户有 sudo 权限

```bash
curl -fsSL https://raw.githubusercontent.com/EggFine/codex-sandbox-fix-ubuntu/v1.0.0/fix.sh | sudo bash -s -- --user "$(id -un)"
```

### 已经是 root，Codex 由另一个用户运行

把 `noop` 替换为运行 Codex 的 Linux 用户名。该用户不需要 sudo 权限。

```bash
curl -fsSL https://raw.githubusercontent.com/EggFine/codex-sandbox-fix-ubuntu/v1.0.0/fix.sh | bash -s -- --user noop
```

> 直接调用会执行远程脚本，地址固定到版本 `v1.0.0`。建议先[查看脚本](https://github.com/EggFine/codex-sandbox-fix-ubuntu/blob/v1.0.0/fix.sh)或使用下方校验方式。在管道中以最后的 `PASS` 为成功标志，下载失败时不要仅凭退出码判断。

### 下载并校验后执行

以下命令供有 sudo 权限的普通用户使用，校验不通过就停止。root 可把最后一行的 `sudo bash fix.sh` 换成 `bash fix.sh --user noop`。

```bash
(
  set -e
  cd "$(mktemp -d)"
  curl -fsSLo fix.sh https://raw.githubusercontent.com/EggFine/codex-sandbox-fix-ubuntu/v1.0.0/fix.sh
  echo 'd8831bb4162972d1cd89be57c0ed974c1a1fd1739a115c43082da7649be96f46  fix.sh' | sha256sum -c -
  sudo bash fix.sh
)
```

默认查找用户的 `~/.local/bin`、`~/.bun/bin` 及系统目录。如果通过 nvm 或其他方式安装，请用普通用户执行 `command -v codex`，再把得到的绝对路径传给 `--codex`。

```bash
sudo bash fix.sh --user "$(id -un)" --codex "$(command -v codex)"
```

## 执行逻辑

1. 切换到指定普通用户的家目录，用最小环境运行 `codex sandbox -P :workspace -- /usr/bin/id -un`。命令成功并返回正确用户名时直接退出。
2. 仅在识别到 Bubblewrap 命名空间权限错误后继续。在宿主机缺少 `/usr/bin/bwrap` 时，通过 APT 安装 `bubblewrap` 并复测。APT 等待 dpkg 锁最长 600 秒。
3. 若仍失败，确认 AppArmor 的非特权用户命名空间限制已开启。按需安装 `apparmor-profiles` 和 `apparmor-utils`，检查 Ubuntu 提供的规则。
4. 从 `/usr/share/apparmor/extra-profiles/bwrap-userns-restrict` 安装到 `/etc/apparmor.d/bwrap-userns-restrict`，采用只添加模式加载，再以相同用户复测。新建的规则文件若加载失败会被移除。
5. 只有沙箱探测通过才报告修复成功。若最后复测仍失败，脚本保留已成功加载的官方配置和已安装的软件包，返回非零状态供排查。

不会修改全局 sysctl、关闭 AppArmor、给 Codex 提权、修改模型或登录配置，也不会主动重启服务器。系统级规则适用于调用 `/usr/bin/bwrap` 的所有应用。检测到已加载的同名策略、本地不同版本、符号链接或显式停用标记时，脚本会停止，避免覆盖管理员的设置。

## 验证与排查

切换到平时运行 Codex 的账户验证。

```bash
command -v bwrap
codex sandbox -P :workspace -- /usr/bin/id -un
```

正常会输出 `/usr/bin/bwrap` 和当前用户名。若首次检测已经通过，系统也可能在使用 Codex 自带的辅助程序。此检查只验证本地沙箱命令，无法判断模型额度、认证、代理、文件写权限或全部工具是否正常。

- **找不到 Codex**　检查 `--user` 和 `--codex`。脚本不会加载个人 shell 配置或用 root 执行 Codex。
- **找不到官方规则**　确认已启用 Ubuntu 的 `noble-updates`，并检查 `apt-cache policy apparmor-profiles`。
- **配置已加载仍失败**　不要全局关闭 AppArmor。用管理员账户查看最近的内核拒绝信息，分享前删去个人信息。
- **容器或 WSL**　自动修复仅面向 Ubuntu 24.04 宿主机。容器运行时和宿主机策略需要分别排查。

```bash
sudo aa-status | grep -i bwrap
sudo journalctl -k -b --since "5 minutes ago" --no-pager | grep -Ei 'apparmor|bwrap|userns' | tail -n 30
```

## 开发与验证

从仓库根目录，以普通用户运行。测试使用临时目录、模拟的 Codex 命令和 AppArmor 解析器，不加载宿主机策略。

```bash
bash -n fix.sh
shellcheck -x fix.sh tests/run.sh
bash tests/run.sh
```

对应的手动修复流程已在 Ubuntu 24.04、Codex CLI 0.180.0 上验证。脚本在 Ubuntu 24.04 容器中完成离线流程测试，另用发行版的实际软件包验证了规则文件及语法。目标主机的内核策略仍须以复测结果为准。

## 参考

- [OpenAI · Linux 沙箱依赖与 Ubuntu 24.04 配置](https://learn.chatgpt.com/docs/sandboxing)
- [Ubuntu 24.04 · 用户命名空间限制](https://documentation.ubuntu.com/release-notes/24.04/#unprivileged-user-namespace-restrictions)
- [Ubuntu · apparmor-profiles 文件清单](https://packages.ubuntu.com/noble-updates/all/apparmor-profiles/filelist)
