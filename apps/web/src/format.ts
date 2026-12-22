export function formatBuildLabel(buildNumber: number, sha: string): string {
  return `build ${buildNumber} (${sha.slice(0, 7)})`;
}
