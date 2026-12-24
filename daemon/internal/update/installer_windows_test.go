//go:build windows

package update

import (
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"syscall"
	"testing"
	"time"

	"golang.org/x/sys/windows"
)

func buildTestExecutable(t *testing.T, dir, output, pkg string) string {
	t.Helper()
	cmd := exec.Command("go", "build", "-o", output, pkg)
	cmd.Dir = dir
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("build %s: %v\n%s", pkg, err, out)
	}
	return output
}

// 真实走通安装版一键升级的助手链路：
// launch-installer 复制更新工具到缓存并启动独立助手，助手等待客户端退出后，
// 停止同安装目录的用户级 daemon，再以静默参数运行已下载的安装包。
// 使用临时目录和模拟程序，不触碰真实安装。
func TestInstallerOneClickEndToEnd(t *testing.T) {
	_, thisFile, _, _ := runtime.Caller(0)
	moduleRoot := filepath.Clean(filepath.Join(filepath.Dir(thisFile), "..", ".."))
	root := t.TempDir()
	cache := filepath.Join(root, "cache")
	installRoot := filepath.Join(root, "install")
	for _, dir := range []string{cache, installRoot} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			t.Fatal(err)
		}
	}

	daemonExe := buildTestExecutable(t, moduleRoot,
		filepath.Join(root, "portway-daemon.exe"), "./cmd/portway-daemon")

	// 模拟安装包：记录收到的静默参数，并检测同安装目录的 daemon 是否已退出。
	sourceDir := filepath.Join(root, "fake_setup")
	if err := os.MkdirAll(sourceDir, 0o700); err != nil {
		t.Fatal(err)
	}
	setupSource := `package main
import ("os"; "strconv"; "strings"; "syscall")
func main() {
	alive := "false"
	if pid, err := strconv.Atoi(os.Getenv("PORTWAY_TEST_DAEMON_PID")); err == nil {
		h, err := syscall.OpenProcess(0x1000, false, uint32(pid))
		if err == nil {
			var code uint32
			if syscall.GetExitCodeProcess(h, &code) == nil && code == 259 { alive = "true" }
			syscall.CloseHandle(h)
		}
	}
	args := strings.Join(os.Args[1:], "\n")
	_ = os.WriteFile(os.Getenv("PORTWAY_TEST_MARK"), []byte(args+"\n daemon_alive="+alive), 0600)
}
`
	setupMain := filepath.Join(sourceDir, "main.go")
	if err := os.WriteFile(setupMain, []byte(setupSource), 0o600); err != nil {
		t.Fatal(err)
	}
	installerExe := buildTestExecutable(t, root,
		filepath.Join(cache, "portway-setup-test.exe"), setupMain)

	// 模拟同安装目录常驻的用户级 daemon。
	daemonDir := filepath.Join(root, "fake_daemon")
	if err := os.MkdirAll(daemonDir, 0o700); err != nil {
		t.Fatal(err)
	}
	daemonSource := `package main
import ("time")
func main() { time.Sleep(60 * time.Second) }
`
	daemonMain := filepath.Join(daemonDir, "main.go")
	if err := os.WriteFile(daemonMain, []byte(daemonSource), 0o600); err != nil {
		t.Fatal(err)
	}
	installedDaemon := buildTestExecutable(t, root,
		filepath.Join(installRoot, "portway-daemon.exe"), daemonMain)

	mark := filepath.Join(root, "installed.args")
	t.Setenv("PORTWAY_TEST_MARK", mark)

	installed := exec.Command(installedDaemon)
	installed.SysProcAttr = &syscall.SysProcAttr{CreationFlags: windows.CREATE_NO_WINDOW}
	if err := installed.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = installed.Process.Kill()
		_ = installed.Wait()
	})
	t.Setenv("PORTWAY_TEST_DAEMON_PID", strconv.Itoa(installed.Process.Pid))

	// 模拟仍存活的客户端进程：启动后保持约 20 秒。
	client := exec.Command("cmd.exe", "/C", "ping -n 20 127.0.0.1 >nul")
	client.SysProcAttr = &syscall.SysProcAttr{CreationFlags: windows.CREATE_NO_WINDOW}
	if err := client.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = client.Process.Kill()
		_ = client.Wait()
	})
	pid := client.Process.Pid

	if err := LaunchInstallerWithRoot(daemonExe, cache, installerExe, installRoot, pid); err != nil {
		t.Fatalf("LaunchInstallerWithRoot: %v", err)
	}

	// 客户端尚未退出时，助手必须等待，不能提前安装或停止 daemon。
	time.Sleep(800 * time.Millisecond)
	if _, err := os.Stat(mark); !os.IsNotExist(err) {
		t.Fatal("installer ran before client exited")
	}
	if !processAlive(installed.Process.Pid) {
		t.Fatal("daemon was stopped before client exited")
	}

	if err := client.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	_ = client.Wait()

	deadline := time.Now().Add(20 * time.Second)
	var args []byte
	for time.Now().Before(deadline) {
		if data, err := os.ReadFile(mark); err == nil {
			args = data
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if args == nil {
		if logs, err := filepath.Glob(filepath.Join(cache, "installer-helper-*", "helper.log")); err == nil {
			for _, log := range logs {
				if data, err := os.ReadFile(log); err == nil {
					t.Logf("%s:\n%s", log, data)
				}
			}
		}
		t.Fatal("installer was not launched after client exited")
	}
	const want = "/VERYSILENT\n/NORESTART\n/SP-\n daemon_alive=false"
	if got := string(args); got != want {
		t.Fatalf("installer result = %q, want %q", got, want)
	}
	if processAlive(installed.Process.Pid) {
		t.Fatal("installation daemon was still running when setup executed")
	}
}
