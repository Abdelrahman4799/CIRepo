import { formatBuildLabel } from './format';

const app = document.querySelector<HTMLDivElement>('#app');
if (app) {
  app.textContent = `CIRepo web — ${formatBuildLabel(0, 'dev0000')}`;
}
