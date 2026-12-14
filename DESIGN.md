# BRUMA — Sistema de diseño

Fuente de verdad visual de Cocina Bruma. Nace del **menú impreso nuevo** (Figma)
y aplica a todo lo que lleve la marca: menú, redes, web pública, tickets,
pase de lealtad, señalética y pantallas para clientes.

- **Figma:** archivo `BRUMA` (`yA1oTyRNWjfdAjln2C79b7`), página **Design System**
  — https://www.figma.com/design/yA1oTyRNWjfdAjln2C79b7/BRUMA
- Página `Menú nuevo` = el menú real; `Componentes` = Platillo, Botón,
  Etiqueta, logo, íconos, anzuelo.
- Si cambias algo aquí, cámbialo en las variables de Figma (y viceversa). Este
  archivo describe; las variables de Figma son las que mandan.

> Alcance: la **marca hacia el cliente**. El dashboard admin (shadcn) y las
> apps internas del POS tienen su propio estilo funcional y no están obligadas a
> seguir esto, salvo lo que ve el cliente (pantalla de cliente, tickets, pases).

---

## 1. Esencia

Marisquería con estilo **minimalista y fancy**: papel crema, tinta verde, un
detalle turquesa. Mucho aire, poca decoración, nada estridente. La firma es el
pez marinero y la línea de pesca con anzuelo.

---

## 2. Color

### Primitivos (colección `Primitivos`, ocultos en Figma)

| Token | Hex | Nombre | Uso |
|---|---|---|---|
| `verde/900` | `#004B49` | Verde profundo | **Color de marca.** Texto, fondos llenos |
| `crema/100` | `#F0EEE1` | Crema | **Papel.** Fondo base |
| `turquesa/500` | `#16BAAE` | Turquesa | **Detalle.** Títulos de sección, anzuelo, líneas |
| `verde/800` | `#1B605D` | Verde línea | Tarjetas sobre verde |
| `verde/700` | `#075757` | Verde tinta | Texto secundario sobre crema |
| `verde/950` | `#00302F` | Verde noche | Tinte sobre verde |
| `crema/50` | `#F7F6EF` | Crema clara | Tarjetas sobre crema |
| `crema/200` | `#E2DFCC` | Crema sombra | Separadores sobre crema |
| `turquesa/300` | `#7FD6D0` | Turquesa claro | Acento legible sobre verde |
| `turquesa/700` | `#0B8F86` | Turquesa hondo | Acento legible sobre crema |
| `verde/900-a08` | `#004B49` 8 % | — | Tinte sutil sobre crema |
| `crema/100-a70` | `#F0EEE1` 72 % | — | Texto secundario sobre verde |
| `crema/100-a20` | `#F0EEE1` 20 % | — | Separadores sobre verde |

### Semánticos (colección `Color`, modos **Crema** y **Verde**)

**Usa siempre los semánticos, no los primitivos.** Cambiar el modo del
contenedor invierte toda la pieza sola.

| Token | Crema (hojas, web) | Verde (portada, pie, redes) | Para qué |
|---|---|---|---|
| `fondo/base` | crema/100 | verde/900 | Fondo de hoja o pantalla |
| `fondo/elevado` | crema/50 | verde/800 | Tarjetas |
| `fondo/tinte` | verde/900-a08 | verde/950 | Bloques sutiles, chips |
| `fondo/invertido` | verde/900 | crema/100 | Franja de contraste (pie del menú) |
| `texto/principal` | verde/900 | crema/100 | Nombres, precios, cuerpo |
| `texto/secundario` | verde/700 | crema/100-a70 | Descripciones, notas |
| `texto/acento` | turquesa/500 | turquesa/500 | Títulos de sección (**solo grandes**) |
| `texto/acento-legible` | turquesa/700 | turquesa/300 | Acento en texto chico |
| `texto/invertido` | crema/100 | verde/900 | Texto sobre `fondo/invertido` |
| `borde/linea` | turquesa/500 | turquesa/500 | Línea de pesca, divisores |
| `borde/sutil` | crema/200 | crema/100-a20 | Separadores discretos |
| `borde/fuerte` | verde/900 | crema/100 | Contorno de etiquetas y botones |
| `accion/primario` | verde/900 | crema/100 | Botón principal |
| `accion/sobre-primario` | crema/100 | verde/900 | Texto del botón principal |
| `accion/acento` | turquesa/500 | turquesa/500 | Anzuelo, íconos, puntos |

**Contraste:** el turquesa `#16BAAE` sobre crema no llega a AA para texto
chico. Úsalo solo en títulos de 28 px o más y en detalles gráficos. Para texto
chico en acento usa `texto/acento-legible`.

### CSS (para la web y cualquier página de cara al cliente)

En Figma, cada variable trae su code syntax `var(--bruma-…)`. Equivalente
listo para pegar:

```css
:root {
  --bruma-verde-900: #004B49;  --bruma-crema-100: #F0EEE1;  --bruma-turquesa-500: #16BAAE;
  --bruma-verde-800: #1B605D;  --bruma-verde-700: #075757;  --bruma-verde-950: #00302F;
  --bruma-crema-50:  #F7F6EF;  --bruma-crema-200: #E2DFCC;
  --bruma-turquesa-300: #7FD6D0; --bruma-turquesa-700: #0B8F86;

  /* Modo Crema (default) */
  --bruma-fondo-base: var(--bruma-crema-100);
  --bruma-fondo-elevado: var(--bruma-crema-50);
  --bruma-fondo-tinte: rgb(0 75 73 / .08);
  --bruma-fondo-invertido: var(--bruma-verde-900);
  --bruma-texto-principal: var(--bruma-verde-900);
  --bruma-texto-secundario: var(--bruma-verde-700);
  --bruma-texto-acento: var(--bruma-turquesa-500);
  --bruma-texto-acento-legible: var(--bruma-turquesa-700);
  --bruma-texto-invertido: var(--bruma-crema-100);
  --bruma-borde-linea: var(--bruma-turquesa-500);
  --bruma-borde-sutil: var(--bruma-crema-200);
  --bruma-borde-fuerte: var(--bruma-verde-900);
  --bruma-accion-primario: var(--bruma-verde-900);
  --bruma-accion-sobre-primario: var(--bruma-crema-100);
  --bruma-accion-acento: var(--bruma-turquesa-500);
}
/* Modo Verde: portada, pie, banners */
.bruma-verde {
  --bruma-fondo-base: var(--bruma-verde-900);
  --bruma-fondo-elevado: var(--bruma-verde-800);
  --bruma-fondo-tinte: var(--bruma-verde-950);
  --bruma-fondo-invertido: var(--bruma-crema-100);
  --bruma-texto-principal: var(--bruma-crema-100);
  --bruma-texto-secundario: rgb(240 238 225 / .72);
  --bruma-texto-acento-legible: var(--bruma-turquesa-300);
  --bruma-texto-invertido: var(--bruma-verde-900);
  --bruma-borde-sutil: rgb(240 238 225 / .2);
  --bruma-borde-fuerte: var(--bruma-crema-100);
  --bruma-accion-primario: var(--bruma-crema-100);
  --bruma-accion-sobre-primario: var(--bruma-verde-900);
}
```

---

## 3. Tipografía

Dos familias, nada más (ambas en Google Fonts):

- **Gloock** (serif de alto contraste): títulos, secciones, nombres de platillo.
  Sustituye a Larken (Adobe Fonts), que es la letra del logo original.
- **Montserrat**: descripciones, **precios**, etiquetas, botones, contacto.

Regla dura: **los precios van en Montserrat.** En Gloock chico, el "$" se lee
como "S".

### Menú impreso (`Menú/*`, hoja carta 816×1056)

| Estilo | Fuente | Tamaño / interlineado / tracking |
|---|---|---|
| Título de página | Gloock | 60 / 88 % / −1 %, tope 60 px |
| Sección | Gloock, en turquesa | 34 / 100 % |
| Platillo | Gloock | 20 / 115 % |
| Precio | Montserrat SemiBold | 14.5 / 115 % |
| Descripción | Montserrat Regular | 12 / 142 % |
| Etiqueta | Montserrat Medium | 9.5 / 120 % / 1 % |
| Nota | Montserrat Italic | 11 / 145 % |
| Versalitas | Montserrat Medium | 14 / 120 % / 30 % |
| Contacto | Montserrat SemiBold | 11 / 120 % |

### Marca (`Marca/*`: redes, web, pantallas, señalética)

| Estilo | Fuente | Tamaño / interlineado / tracking |
|---|---|---|
| Display | Gloock | 72 / 88 % / −1 % |
| Título | Gloock | 44 / 95 % / −0.5 % |
| Subtítulo | Gloock | 28 / 105 % |
| Platillo | Gloock | 20 / 115 % |
| Cuerpo | Montserrat Regular | 16 / 150 % |
| Cuerpo chico | Montserrat Regular | 14 / 145 % |
| Precio | Montserrat SemiBold | 16 / 115 % |
| Botón | Montserrat SemiBold, MAYÚSCULAS | 14 / 100 % / 4 % |
| Versalitas | Montserrat Medium, MAYÚSCULAS | 12 / 120 % / 30 % |

### Redes (`Social/*`, lienzo de 1080 px)

| Estilo | Fuente | Tamaño / interlineado / tracking |
|---|---|---|
| Título | Gloock | 132 / 90 % / −1.5 % |
| Fecha | Gloock | 50 / 100 % / −0.5 % |
| Cuerpo | Montserrat Regular | 30 / 145 % |
| Detalle | Montserrat Regular | 24 / 130 % |
| Versalitas | Montserrat Medium, MAYÚSCULAS | 22 / 120 % / 30 % |
| Estado | Montserrat SemiBold, MAYÚSCULAS | 20 / 100 % / 14 % |

---

## 4. Espacio y forma

- **Espaciado** (colección `Espaciado`): `2xs 4` · `xs 8` · `sm 12` · `md 16` ·
  `lg 24` · `xl 32` · `2xl 44` · `3xl 64`.
- **Retícula del menú:** hoja carta 816×1056, `layout/margen-hoja` 52, dos
  columnas `layout/columna` 328 (x = 52 y x = 436), `layout/medianil` 56. Entre
  columnas va una línea turquesa rematada con el anzuelo.
- **Radios** (colección `Radio`): `sm 10` para campos · `tarjeta 20` para
  tarjetas y el pie · `foto 28` para fotos de platillo · `full` para botones y
  etiquetas.
- **Sin sombras ni degradados.** La profundidad sale del cambio de color
  (crema a crema clara, verde a verde línea).
- Trazos finos: 1 a 1.75 px.

---

## 5. Componentes (página `Componentes` en Figma)

Todos usan tokens semánticos, así que se invierten solos en modo Verde. Se
editan por propiedades (`setProperties`), sin tocar las capas internas.

- **Platillo** (`Precio=Único` / `Precio=Pieza y orden`): nombre en Gloock,
  precio en Montserrat alineado a la derecha y descripción abajo. Las etiquetas
  de precio se pueden cambiar (Mediano/Grande, Pieza/Orden de 3).
- **Botón** (`Estilo=Primario | Secundario | Texto`, prop `Texto`): pill,
  versalitas. Primario lleno, Secundario con contorno de 1.5 y Texto subrayado.
- **Etiqueta** (`Estado=Normal | Seleccionada`, prop `Texto`): pill con
  contorno de 1 y texto `Menú/Etiqueta`. Sirve para opciones como las
  preparaciones del filete.
- **Logo:** isotipo (pez marinero con caña) y logotipo BRUMA. Van en crema
  sobre verde (la opción preferida) o en verde sobre crema; nunca en otro color.
- **Anzuelo y línea:** siempre turquesa. Cierran la línea divisoria y aparecen
  en la portada.
- **Íconos de contacto** (Instagram, TikTok, WhatsApp): monocromáticos, del
  color del texto y de la altura de la letra.

- **Horario** (`Tipo=Cerrado | Abierto`, props `Fecha`, `Detalle`, `Estado`):
  fila de 904 px para avisos en redes. Cerrado lleva una pill con contorno y
  Abierto una pill turquesa.

### Posts de Instagram (página `Posts` en Figma)

- Formatos: **Post 1080×1350** (4:5) y **Story 1080×1920**. Nombre del frame:
  `AAAA-MM · Tema · Post|Story`.
- Por default en **modo Verde**: fondo verde, texto crema, la línea de pesca
  con anzuelo arriba a la derecha y el logotipo BRUMA con `cocinabruma.mx` en
  el pie.
- Márgenes laterales de 88. En la story, nada importante en los 250 px de
  arriba ni de abajo (ahí van la interfaz de IG y la barra de respuesta).
- Estructura: versalitas en turquesa legible (tema) → título Gloock → una línea
  de cuerpo → contenido (filas de Horario, platillo o foto) → pie.

- **Día** (`Grupo=Semana | Finde`, prop `Letra`) y **Fila horas**
  (`Grupo=Semana | Finde`, props `Días` y `Horas`): para avisos de horario de
  apertura. El color liga cada día con su horario: verde para lunes a jueves y
  turquesa para viernes a domingo.

### Impresos (flyer)

- Figma solo trabaja en RGB. El flyer se diseña en un frame de **1080×1643**:
  es media carta (5.5×8.5 in) más **0.125 in de rebase** por lado (5.75×8.75
  in) y tiene guías en el corte (23.5 px). El texto queda a 92 px o más del
  borde.
- Para pasarlo a CMYK: se exporta a 1725×2625 px (300 dpi) y se convierte con
  el perfil `Generic CMYK Profile.icc` de macOS en modo perceptual (Pillow +
  ImageCms). Salen un TIFF y un PDF, los dos CMYK a 300 dpi.
- Valores CMYK de la paleta (perfil Generic CMYK). Pide prueba de color a la
  imprenta, sobre todo para el turquesa:

| Color | CMYK |
|---|---|
| Verde profundo `#004B49` | C89 M35 Y52 K44 |
| Crema `#F0EEE1` | C5 M4 Y9 K0 |
| Turquesa `#16BAAE` | C68 M1 Y33 K0 |

- QR impreso: mínimo 2 cm de lado.

---

## 6. Sí / No

**Sí**
- Fondo crema con texto verde como base. Verde lleno para portada, pie y
  piezas de redes.
- Turquesa solo para títulos de sección grandes y detalles (anzuelo, líneas,
  íconos).
- Gloock para nombres y Montserrat para precios y descripciones.
- Mucho aire: márgenes generosos y columnas alineadas.
- Reglas y avisos en puro texto (por ejemplo, las reglas de paquete).
- Fotos reales del platillo, con luz natural y plato blanco, con esquinas de 28
  o con el plato recortado en círculo.

**No**
- Texto chico en turquesa sobre crema.
- Precios en Gloock.
- Sombras, degradados, contornos gruesos o colores fuera de la paleta.
- Títulos gigantes: en hoja carta el tope es 60 px.
- Etiquetas o listas decorativas para explicar reglas. El dueño ya las probó y
  prefiere texto.
- Fotos de stock.
- Versalitas de relleno encima del título ("TARJETA DE LEALTAD" sobre "¡Nos
  encanta tenerte de vuelta!"). Solo van cuando dan un dato que el título no
  trae, como la fecha en "A partir del 15 de enero". Si repiten lo que ya dice
  el título o la pieza, sobran.

---

## 7. Impresión térmica (tickets y comandas)

La térmica es monocroma y solo imprime Latin-1. Ahí la identidad se reduce al
logo raster y a la jerarquía de tamaños. Las reglas técnicas están en
`CLAUDE.md` → "Impresora: solo caracteres U+0000–U+00FF".
