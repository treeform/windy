// Installed before Windy initializes, just for the browser wheel regression.
const wheelPlatforms = {
  windows: { platform: '', userAgentData: { platform: 'Windows' } },
  mac: { platform: 'MacIntel', userAgentData: undefined },
  linux: { platform: 'Linux x86_64', userAgentData: undefined }
};
const wheelHosts = Object.keys(wheelPlatforms);
const wheelProfile = new URLSearchParams(location.search).get('host') || wheelHosts[0];
for (const [name, value] of Object.entries(wheelPlatforms[wheelProfile])) {
  Object.defineProperty(navigator, name, { value, configurable: true });
}
