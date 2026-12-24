//go:build windows

package update

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

// stopInstallDaemons 终止同一安装目录中、与当前会话一致的用户级 daemon 进程。
// 客户端退出后这些进程仍独立常驻并占用 portway-daemon.exe，会让 Inno Setup
// 静默替换文件失败。按会话过滤，避免误停 Session 0 的系统服务。
func stopInstallDaemons(root string) error {
	root = filepath.Clean(root)
	session, ok := processSessionID(os.Getpid())
	if !ok {
		return fmt.Errorf("读取当前会话失败")
	}

	snap, err := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPPROCESS, 0)
	if err != nil {
		return err
	}
	defer windows.CloseHandle(snap)

	var entry windows.ProcessEntry32
	entry.Size = uint32(unsafe.Sizeof(entry))
	var pids []int
	for err := windows.Process32First(snap, &entry); err == nil; err = windows.Process32Next(snap, &entry) {
		pid := int(entry.ProcessID)
		if pid <= 0 || pid == os.Getpid() {
			continue
		}
		handle, err := windows.OpenProcess(
			windows.PROCESS_QUERY_LIMITED_INFORMATION|windows.PROCESS_TERMINATE,
			false, entry.ProcessID)
		if err != nil {
			continue
		}
		buf := make([]uint16, windows.MAX_PATH)
		size := uint32(len(buf))
		if err := windows.QueryFullProcessImageName(handle, 0, &buf[0], &size); err == nil {
			path := windows.UTF16ToString(buf[:size])
			if strings.EqualFold(filepath.Dir(path), root) &&
				strings.EqualFold(filepath.Base(path), "portway-daemon.exe") {
				if s, ok := processSessionIDByHandle(handle); ok && s == session {
					_ = windows.TerminateProcess(handle, 0)
					pids = append(pids, pid)
				}
			}
		}
		_ = windows.CloseHandle(handle)
	}

	deadline := time.Now().Add(3 * time.Second)
	for _, pid := range pids {
		for processAlive(pid) && time.Now().Before(deadline) {
			time.Sleep(50 * time.Millisecond)
		}
	}
	return nil
}

func processSessionID(pid int) (uint32, bool) {
	handle, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, uint32(pid))
	if err != nil {
		return 0, false
	}
	defer windows.CloseHandle(handle)
	return processSessionIDByHandle(handle)
}

func processSessionIDByHandle(handle windows.Handle) (uint32, bool) {
	var token windows.Token
	if err := windows.OpenProcessToken(handle, windows.TOKEN_QUERY, &token); err != nil {
		return 0, false
	}
	defer windows.CloseHandle(windows.Handle(token))
	var session uint32
	var returned uint32
	if err := windows.GetTokenInformation(token, windows.TokenSessionId,
		(*byte)(unsafe.Pointer(&session)), uint32(unsafe.Sizeof(session)), &returned); err != nil {
		return 0, false
	}
	return session, true
}
