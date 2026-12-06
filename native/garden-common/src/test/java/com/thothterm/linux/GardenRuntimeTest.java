/*
 * Copyright (C) 2026 ThothTerm.  All rights reserved.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *      http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package com.thothterm.linux;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

import java.util.List;
import java.util.Map;

public class GardenRuntimeTest {
    private static GardenRuntime runtime() {
        return new GardenRuntime(
                "/data/app/com.thothterm.ubuntu/lib/arm64/libproot.so",
                "/data/app/com.thothterm.ubuntu/lib/arm64/libproot_loader.so",
                "/data/user/0/com.thothterm.ubuntu/files/linux/ubuntu-26.04/rootfs",
                "/data/user/0/com.thothterm.ubuntu/files/linux/runtime/lib",
                "/data/user/0/com.thothterm.ubuntu/files/linux/runtime/tmp",
                "/data/user/0/com.thothterm.ubuntu/files/linux/runtime/resolv.conf",
                "xterm-256color");
    }

    @Test
    public void provisioningLeavesNothingBehind() {
        // The app waits for provisioning's PRoot to exit, so a script must not
        // leave anything running -- the opposite of an interactive window.
        List<String> argv = runtime().buildProvisioningArgv(java.util.Arrays.asList("/bin/sh", "-c", "true"));
        assertTrue(argv.contains("--kill-on-exit"));
        assertFalse(argv.contains("--hangup-on-exit"));
        assertEquals("true", argv.get(argv.size() - 1));
    }

    @Test
    public void argvEntersUbuntuAsFakeRootInHome() {
        List<String> argv = runtime().buildArgv();

        assertEquals("/data/app/com.thothterm.ubuntu/lib/arm64/libproot.so", argv.get(0));
        assertTrue(argv.contains("--rootfs=/data/user/0/com.thothterm.ubuntu/files/linux/ubuntu-26.04/rootfs"));
        assertTrue(argv.contains("--root-id"));
        // A window hangs up like a terminal; --kill-on-exit would kill nohup'd jobs.
        assertTrue(argv.contains("--hangup-on-exit"));
        assertFalse(argv.contains("--kill-on-exit"));
        assertTrue(argv.contains("--cwd=" + GardenRuntime.LINUX_HOME));
        assertTrue(argv.contains("--bind=/dev"));
        assertTrue(argv.contains("--bind=/proc"));
        assertTrue(argv.contains("--bind=/sys"));
        assertTrue(argv.contains("--bind=/data/user/0/com.thothterm.ubuntu/files/linux/runtime/resolv.conf:/etc/resolv.conf"));
        assertTrue(argv.contains("/usr/bin/su"));
        assertTrue(argv.contains("-m"));
        assertTrue(argv.contains("senzu"));
        assertTrue(argv.contains("/bin/bash"));
        // su options must precede the user name, and -i is not a su option.
        assertTrue(argv.indexOf("/usr/bin/su") < argv.indexOf("senzu"));
        assertTrue(argv.indexOf("-s") < argv.indexOf("senzu"));
        assertFalse("su must not receive -i", argv.contains("-i"));
        assertFalse(argv.contains("--login"));
        assertFalse("must not bind the whole Android /data", argv.contains("--bind=/data"));
    }

    @Test
    public void environmentTargetsRuntimeAndDoesNotLeakPreload() {
        Map<String, String> env = runtime().buildEnvironment();

        assertEquals("/home/senzu", env.get("HOME"));
        assertEquals("senzu", env.get("USER"));
        assertEquals("senzu", env.get("LOGNAME"));
        assertEquals("/bin/bash", env.get("SHELL"));
        assertEquals("/data/app/com.thothterm.ubuntu/lib/arm64/libproot_loader.so",
                env.get("PROOT_LOADER"));
        assertEquals("/data/user/0/com.thothterm.ubuntu/files/linux/runtime/lib",
                env.get("LD_LIBRARY_PATH"));
        assertEquals("xterm-256color", env.get("TERM"));
        assertEquals("C.UTF-8", env.get("LANG"));
        assertEquals("C.UTF-8", env.get("LC_ALL"));
        assertEquals("1", env.get("SYSTEMD_IN_CHROOT"));
        assertFalse(env.containsKey("LD_PRELOAD"));
        assertFalse(env.containsKey("ENV"));
    }

    @Test
    public void envArrayMatchesMap() {
        Map<String, String> env = runtime().buildEnvironment();
        String[] array = GardenRuntime.toEnvArray(env);
        assertEquals(env.size(), array.length);
        boolean found = false;
        for (String entry : array) {
            if (entry.equals("HOME=/home/senzu")) found = true;
        }
        assertTrue(found);
    }

    @Test
    public void extraDevShmBindComesAfterDev() {
        GardenRuntime rt = new GardenRuntime(
                "/data/app/com.thothterm.debian/lib/arm64/libproot.so",
                "/data/app/com.thothterm.debian/lib/arm64/libproot_loader.so",
                "/data/data/com.thothterm.debian/files/linux/debian-13/rootfs",
                "/data/data/com.thothterm.debian/files/linux/runtime/lib",
                "/data/data/com.thothterm.debian/files/linux/runtime/tmp",
                "/data/data/com.thothterm.debian/files/linux/runtime/resolv.conf",
                "xterm-256color",
                java.util.Collections.singletonList(
                        "--bind=/data/data/com.thothterm.debian/files/linux/runtime/shm:/dev/shm"),
                java.util.Collections.emptyMap());
        List<String> argv = rt.buildArgv();
        String shmBind = "--bind=/data/data/com.thothterm.debian/files/linux/runtime/shm:/dev/shm";
        assertTrue(argv.contains(shmBind));
        assertTrue(argv.indexOf("--bind=/dev") < argv.indexOf(shmBind));
    }

    @Test
    public void userCommandArgvRunsAsThothWithExitPolicyAndExtraBinds() {
        List<String> argv = runtime().buildUserCommandArgv(
                "--kill-on-exit",
                "/bin/sh",
                "exec /usr/bin/python3 -u /run/herdr-exec/execd.py",
                java.util.Collections.singletonList("--bind=/tmp/exec:/run/herdr-exec"));
        assertTrue(argv.contains("--kill-on-exit"));
        assertFalse(argv.contains("--hangup-on-exit"));
        assertTrue(argv.contains("--bind=/tmp/exec:/run/herdr-exec"));
        assertTrue(argv.contains(GardenRuntime.GUEST_SU));
        int suIdx = argv.indexOf(GardenRuntime.GUEST_SU);
        assertEquals("-m", argv.get(suIdx + 1));
        assertEquals("-s", argv.get(suIdx + 2));
        assertEquals("/bin/sh", argv.get(suIdx + 3));
        assertEquals("senzu", argv.get(suIdx + 4));
        assertEquals("-c", argv.get(suIdx + 5));
        assertEquals("exec /usr/bin/python3 -u /run/herdr-exec/execd.py", argv.get(suIdx + 6));
    }
}
