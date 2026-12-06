package dev.senzu.term;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertTrue;

import com.thothterm.linux.DeviceArchitecture;
import com.thothterm.linux.DistroInfo;
import com.thothterm.linux.GardenRuntime;
import com.thothterm.linux.RootfsState;

import org.junit.Rule;
import org.junit.Test;
import org.junit.rules.TemporaryFolder;

import java.io.File;
import java.io.FileInputStream;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.Map;
import java.util.Properties;

/**
 * Validates the Debian 13 ARM64 Linux runtime integration for SenzuTerm.
 */
public class LinuxRuntimeIntegrationTest {

    @Rule
    public TemporaryFolder temporaryFolder = new TemporaryFolder();

    @Test
    public void testArm64AbiSupport() {
        assertTrue("arm64-v8a must be supported",
                DeviceArchitecture.isArm64Supported(new String[]{"arm64-v8a"}));
        assertFalse("x86 must be rejected for garden runtime",
                DeviceArchitecture.isArm64Supported(new String[]{"x86"}));
    }

    private static File findFile(String relativeFromRepoRoot) {
        File dir = new File(".").getAbsoluteFile();
        while (dir != null) {
            File target = new File(dir, relativeFromRepoRoot);
            if (target.exists()) {
                return target;
            }
            dir = dir.getParentFile();
        }
        return new File(relativeFromRepoRoot);
    }

    @Test
    public void testDistroPropertiesLoadedAndPinned() throws Exception {
        File distroFile = findFile("native/garden-debian/src/main/assets/garden/distro.properties");
        assertTrue("distro.properties must exist at " + distroFile.getAbsolutePath(), distroFile.exists());

        Properties props = new Properties();
        try (InputStream in = new FileInputStream(distroFile)) {
            props.load(in);
        }

        assertEquals("SenzuTerm Trixie", props.getProperty("editionName"));
        assertEquals("Debian", props.getProperty("distroName"));
        assertEquals("13 (trixie)", props.getProperty("distroVersion"));
        assertEquals("debian-trixie", props.getProperty("distroDir"));
        assertEquals("aarch64", props.getProperty("architecture"));
        assertEquals("thothterm-debian-trixie-arm64-rootfs-f6520ff1c6ee.tgz", props.getProperty("assetName"));
        assertEquals("f6520ff1c6eeb28ead2d175e6733da4c970459a291b1bd60f992f1655c5d0677", props.getProperty("sha256"));
        assertEquals("62445701", props.getProperty("compressedSize"));
    }

    @Test
    public void testDebianRootfsArchivePresentAndVerified() throws Exception {
        File rootfsArchive = findFile("native/garden-debian/build/garden/rootfs-assets/garden/rootfs/thothterm-debian-trixie-arm64-rootfs-f6520ff1c6ee.tgz");
        assertTrue("Staged rootfs archive must exist at " + rootfsArchive.getAbsolutePath(), rootfsArchive.exists());
        assertEquals("Rootfs size must match pinned compressedSize", 62445701L, rootfsArchive.length());
    }

    @Test
    public void testProotRuntimeArgvConstructionForSenzuTerm() {
        String appId = "dev.senzu.term";
        String prootPath = "/data/app/" + appId + "/lib/arm64/libproot.so";
        String loaderPath = "/data/app/" + appId + "/lib/arm64/libproot_loader.so";
        String rootfsDir = "/data/user/0/" + appId + "/files/linux/debian-trixie/rootfs";
        String runtimeLibDir = "/data/user/0/" + appId + "/files/linux/runtime/lib";
        String prootTmpDir = "/data/user/0/" + appId + "/files/linux/runtime/tmp";
        String resolverFile = "/data/user/0/" + appId + "/files/linux/runtime/resolv.conf";

        GardenRuntime runtime = new GardenRuntime(
                prootPath, loaderPath, rootfsDir, runtimeLibDir, prootTmpDir, resolverFile, "xterm-256color");

        List<String> argv = runtime.buildArgv();

        assertEquals(prootPath, argv.get(0));
        assertTrue(argv.contains("--rootfs=" + rootfsDir));
        assertTrue(argv.contains("--root-id"));
        assertTrue(argv.contains("--link2symlink"));
        assertTrue(argv.contains("--hangup-on-exit"));
        assertTrue(argv.contains("--cwd=" + GardenRuntime.LINUX_HOME));
        assertTrue(argv.contains("--bind=/dev"));
        assertTrue(argv.contains("--bind=/proc"));
        assertTrue(argv.contains("--bind=/sys"));
        assertTrue(argv.contains(GardenRuntime.GUEST_SU));
        assertTrue(argv.contains("-m"));
        assertTrue(argv.contains("-s"));
        assertTrue(argv.contains(GardenRuntime.GUEST_SHELL));
        assertTrue(argv.contains("senzu"));

        Map<String, String> env = runtime.buildEnvironment();
        assertEquals(GardenRuntime.LINUX_HOME, env.get("HOME"));
        assertEquals("senzu", env.get("USER"));
        assertEquals("senzu", env.get("LOGNAME"));
        assertEquals(GardenRuntime.GUEST_SHELL, env.get("SHELL"));
        assertEquals("xterm-256color", env.get("TERM"));
        assertEquals(loaderPath, env.get("PROOT_LOADER"));
        assertEquals(runtimeLibDir, env.get("LD_LIBRARY_PATH"));
        assertEquals("1", env.get("SYSTEMD_IN_CHROOT"));
        assertEquals("C.UTF-8", env.get("LANG"));
    }

    @Test
    public void testRootfsStatePersistence() throws Exception {
        File stateFile = new File(temporaryFolder.newFolder("linux"), "state.properties");
        RootfsState state = new RootfsState();
        state.imageId = "debian-trixie-arm64-f6520ff1c6ee";
        state.distroVersion = "13 (trixie)";
        state.architecture = "aarch64";
        state.imageSha256 = "f6520ff1c6eeb28ead2d175e6733da4c970459a291b1bd60f992f1655c5d0677";
        state.schemaVersion = 1;
        state.complete = true;
        state.write(stateFile);

        RootfsState read = RootfsState.read(stateFile);
        assertTrue(read.complete);
        assertTrue(read.isInstalled());
        assertEquals("debian-trixie-arm64-f6520ff1c6ee", read.imageId);
    }

    @Test
    public void testArchDistroAndPaletteAssetsLoadAndStayUnembedded() throws Exception {
        File distroFile = findFile("native/garden-arch/src/main/assets/garden/arch/distro.properties");
        assertTrue("Arch distro.properties must exist at " + distroFile.getAbsolutePath(), distroFile.exists());
        DistroInfo info;
        try (InputStream in = new FileInputStream(distroFile)) {
            info = DistroInfo.load(in);
        }

        assertEquals("SenzuTerm Rolling", info.editionName());
        assertEquals("Arch Linux ARM", info.distroName());
        assertEquals("arch-aarch64", info.distroDir());
        assertEquals("aarch64", info.architecture());
        assertEquals(7683, info.lanPort());
        assertEquals(DistroInfo.PACMAN, info.packageManager());
        assertEquals("wheel", info.adminGroup());
        assertEquals("archlinuxarm", info.pacmanKeyring());
        assertEquals("68B3537F39A313B3E574D06777193F152BDBE6A6", info.packageSigningKey());
        assertTrue(info.sourceUrl().startsWith("https://github.com/gr1ksdev/SenzuTerm/releases/download/"));

        File paletteFile = findFile("native/garden-arch/src/main/assets/garden/arch/palette.properties");
        assertTrue("Arch palette.properties must exist at " + paletteFile.getAbsolutePath(), paletteFile.exists());
        com.thothterm.linux.GardenPalette palette;
        try (InputStream in = new FileInputStream(paletteFile)) {
            palette = com.thothterm.linux.GardenPalette.load(in);
        }
        assertNotNull(palette);

        File unembeddedDir = findFile("native/garden-arch/src/main/assets/garden/rootfs");
        assertFalse("Arch rootfs must not be embedded in APK assets", unembeddedDir.exists());
    }
}
