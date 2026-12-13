type PageMeta = { title?: string; name?: string; property?: string; content?: string; description?: string };

/** Complete each leaf's metadata without changing its own title or privacy flags. */
export function completeRouteMeta(input: PageMeta[]): PageMeta[] {
  const title = input.find(item => item.title)?.title ?? 'متجر الأغبري';
  const description = input.find(item => item.name === 'description')?.content
    ?? input.find(item => item.description)?.description
    ?? `${title.split('|')[0]?.trim() ?? title} في متجر الأغبري للتجارة بالجملة وإدارة الحساب التجاري.`;
  const result = input.map(({ description: _legacy, ...item }) => item);
  const add = (item: PageMeta) => {
    if (!result.some(existing => item.name ? existing.name === item.name : existing.property === item.property)) result.push(item);
  };
  add({ name: 'description', content: description });
  add({ property: 'og:title', content: title });
  add({ property: 'og:description', content: description });
  add({ property: 'og:type', content: 'website' });
  add({ name: 'twitter:card', content: 'summary_large_image' });
  return result;
}
