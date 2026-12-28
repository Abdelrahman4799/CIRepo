const API_URL = 'https://qa.enspct.example/api';

interface Item {
  id: number;
  name: string;
}

export async function showResults(list: HTMLElement, query: string): Promise<void> {
  const response = await fetch(`${API_URL}/items/search?q=${encodeURIComponent(query)}&page=1&pageSize=20`);
  const items = (await response.json()) as Item[];
  list.innerHTML = items.map((item) => `<li>${item.name}</li>`).join('');
}
