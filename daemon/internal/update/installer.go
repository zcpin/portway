package update

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
)

const maxInstallerWait = 45 * time.Second

// LaunchInstaller starts a detached helper copied into the user cache so the
// installer can run after the client has exited and the installation directory
// is no longer locked. Only packages previously downloaded into cache are
// accepted; the client PID prevents starting before the client is gone.
func LaunchInstaller(executable, cache, installerPath string, clientPID int) error {
	return LaunchInstallerWithRoot(executable, cache, installerPath, "", clientPID)
}

// LaunchInstallerWithRoot additionally passes the installation directory so the
// helper can stop user daemons launched by the client before running setup.
func LaunchInstallerWithRoot(executable, cache, installerPath, installRoot string, clientPID int) error {
	if runtime.GOOS != "windows" {
		return errors.New("installer one-click upgrade is only supported on Windows")
	}
	if clientPID <= 0 || clientPID == os.Getpid() {
		return errors.New("invalid client PID")
	}
	if installRoot != "" && !filepath.IsAbs(installRoot) {
		return errors.New("invalid installation root")
	}
	if !filepath.IsAbs(installerPath) || !within(cache, installerPath) ||
		!strings.EqualFold(filepath.Ext(installerPath), ".exe") {
		return errors.New("invalid installer package path")
	}
	info, err := os.Stat(installerPath)
	if err != nil || !info.Mode().IsRegular() || info.Size() <= 0 || info.Size() > maxDownload {
		return errors.New("invalid installer package")
	}
	dir, err := os.MkdirTemp(cache, "installer-helper-")
	if err != nil {
		return err
	}
	helper := filepath.Join(dir, "helper.exe")
	if err := copyExecutable(executable, helper); err != nil {
		return err
	}
	log, err := os.OpenFile(filepath.Join(dir, "helper.log"), os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return err
	}
	defer log.Close()
	args := []string{
		"update", "apply-installer",
		"-path", installerPath,
		"-pid", strconv.Itoa(clientPID),
	}
	if installRoot != "" {
		args = append(args, "-root", installRoot)
	}
	cmd := exec.Command(helper, args...)
	cmd.Dir = dir
	hideChild(cmd)
	cmd.Stdout, cmd.Stderr = log, log
	return cmd.Start()
}

// ApplyInstaller waits for the client to exit, then runs the verified installer
// silently. It is invoked only by the detached helper created in LaunchInstaller.
func ApplyInstaller(installerPath string, clientPID int) error {
	return ApplyInstallerWithRoot(installerPath, clientPID, "")
}

// ApplyInstallerWithRoot also stops user daemons belonging to the same
// installation before running setup, so Inno Setup can replace the bundled
// portway-daemon.exe. System services must still be stopped by the service
// manager as documented.
func ApplyInstallerWithRoot(installerPath string, clientPID int, installRoot string) error {
	if runtime.GOOS != "windows" {
		return errors.New("installer one-click upgrade is only supported on Windows")
	}
	if clientPID <= 0 || !filepath.IsAbs(installerPath) {
		return errors.New("invalid installer request")
	}
	if installRoot != "" && !filepath.IsAbs(installRoot) {
		return errors.New("invalid installation root")
	}
	deadline := time.Now().Add(maxInstallerWait)
	for processAlive(clientPID) && time.Now().Before(deadline) {
		time.Sleep(200 * time.Millisecond)
	}
	if processAlive(clientPID) {
		return errors.New("client did not exit before installer started")
	}
	if installRoot != "" {
		if err := stopInstallDaemons(installRoot); err != nil {
			return fmt.Errorf("停止此安装的 daemon 失败: %w", err)
		}
	}
	cmd := exec.Command(installerPath, "/VERYSILENT", "/NORESTART", "/SP-")
	hideChild(cmd)
	return cmd.Run()
}
