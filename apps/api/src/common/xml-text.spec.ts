import { XMLParser } from 'fast-xml-parser';
import { decodeXmlText, XML_TEXT_OPTIONS } from './xml-text.js';

describe('texto do XML', () => {
  it('troca as entidades do XML e os códigos de caractere', () => {
    expect(decodeXmlText('F&amp;F &lt;A&gt; &quot;B&quot; D&apos;AGUA &#233; &#xE7;')).toBe('F&F <A> "B" D\'AGUA é ç');
  });

  it('troca uma vez só e deixa como veio o que não é entidade', () => {
    expect(decodeXmlText('A &amp;lt; B & C &nada; &#0; &#xD800;')).toBe('A &lt; B & C &nada; &#0; &#xD800;');
  });

  it('no parser, o campo chega pronto e continua texto', () => {
    const parser = new XMLParser({ ...XML_TEXT_OPTIONS, parseTagValue: false });
    expect(parser.parse('<a><n>J&amp;J LTDA</n><c>0012</c></a>')).toEqual({ a: { n: 'J&J LTDA', c: '0012' } });
  });
});
