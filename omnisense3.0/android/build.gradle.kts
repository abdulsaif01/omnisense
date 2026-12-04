allprojects {
    repositories {
        google()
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

    if (project.name != "app") {
        project.afterEvaluate {
            extensions.findByType(com.android.build.gradle.LibraryExtension::class.java)?.apply {
                compileOptions {
                    sourceCompatibility = JavaVersion.VERSION_17
                    targetCompatibility = JavaVersion.VERSION_17
                }
            }
            tasks.withType<JavaCompile>().configureEach {
                sourceCompatibility = JavaVersion.VERSION_17.toString()
                targetCompatibility = JavaVersion.VERSION_17.toString()
            }
            tasks.matching { it.javaClass.name.contains("KotlinCompile") }.configureEach {
                try {
                    val getCompilerOptions = this.javaClass.getMethod("getCompilerOptions")
                    val compilerOptions = getCompilerOptions.invoke(this)
                    val getJvmTarget = compilerOptions.javaClass.getMethod("getJvmTarget")
                    val jvmTargetProp = getJvmTarget.invoke(compilerOptions)
                    val jvmTargetEnum = Class.forName("org.jetbrains.kotlin.gradle.dsl.JvmTarget")
                    val jvm17 = jvmTargetEnum.getField("JVM_17").get(null)
                    jvmTargetProp.javaClass.getMethod("set", Any::class.java).invoke(jvmTargetProp, jvm17)
                } catch (_: Exception) {
                }
            }
        }
    }
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
