allprojects {
    repositories {
        google()
        mavenCentral()
        maven {
            url = uri("https://storage.googleapis.com/download.flutter.io")
        }
    }
    // Propriedades herdadas pelos módulos nativos integrados (:emulatorview, :libtermexec, :garden-common)
    extra.set("compileSdk", 36)
    extra.set("targetSdkVersion", 36)
    extra.set("minSdkVersion", 26)
    extra.set("buildToolsVersion", "37.0.0")
    extra.set("ndkVersion", "23.2.8568313")
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
    if (project.path != ":app" && project.path != ":emulatorview" && project.path != ":libtermexec" && project.path != ":garden-common") {
        project.evaluationDependsOn(":app")
    }
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}

