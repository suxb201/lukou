// 源码目录里的占位值。应用安装扩展时会在安装目录里生成带内容哈希的同名文件，
// 运行中的扩展据此判断自己是否已过期（见 core.mjs 的 shouldReload）。
export const BUILD_ID = "dev";
