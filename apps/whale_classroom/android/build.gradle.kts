// build.gradle.kts shares Android dependency repositories and build paths across
// the app and its plugins. The optional mirror supplies Google Maven groups
// when local connectivity prevents access to the default Google repository.
allprojects {
    repositories {
        // Limit the optional Google Maven mirror to known Google and Android groups.
        val mirror = System.getenv("CLASSROOM_GOOGLE_MAVEN")
        if (mirror == null) {
            google()
        } else {
            maven(url = uri(mirror)) {
                content {
                    includeGroupByRegex("com\\.android(\\..*)?")
                    includeGroupByRegex("androidx(\\..*)?")
                    includeGroupByRegex("com\\.google\\.(android|testing)(\\..*)?")
                }
            }
        }
        mavenCentral()
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
