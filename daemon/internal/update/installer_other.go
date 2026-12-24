//go:build !windows

package update

func stopInstallDaemons(string) error { return nil }
