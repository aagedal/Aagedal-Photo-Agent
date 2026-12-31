# Translation guide — Aagedal Photo Agent (macOS photo app for press photographers)

The app is a Photo Mechanic–style photo browser/metadata editor (IPTC/XMP captions,
keywords, ratings, colour labels, FTP delivery, deadline workflows) with a Lightroom /
Camera Raw–style develop editor (exposure, masks, crop), face recognition, sports
jersey-number tagging, import from cards, analysis/maps, and an MCP automation helper.

Target languages (catalog codes): `nb` (Norwegian Bokmål), `de` (German), `fr` (French),
`es` (Spanish, neutral/Spain), `zh-Hans` (Simplified Chinese).

## Rules
1. Translate the meaning for a macOS app UI. Follow Apple's macOS terminology for each
   language (e.g. de "Einstellungen", fr "Réglages", es "Ajustes", nb "Innstillinger",
   zh "设置"; Cancel = Avbryt/Abbrechen/Annuler/Cancelar/取消; OK stays OK / 好 for zh).
   For develop/editing terms use Adobe Lightroom/Camera Raw's official localized
   terms; for metadata use IPTC/Photo Mechanic conventions (glossary below).
2. Preserve every format specifier EXACTLY and the same count: `%@`, `%lld`, `%d`,
   `%ld`, `%f`, `%.1f`, `%1$@`, `%2$lld`, `%%` etc. If you need to reorder arguments,
   use positional forms (`%1$@`, `%2$lld`) for ALL specifiers in that string.
   Keep `\n`, leading/trailing spaces, ellipsis "…" (use "…" not "..." if source has "…"),
   SF-style symbols, keyboard glyphs (⌘ ⌥ ⇧ ⏎), markdown (`**bold**`, `[link](url)`)
   and `^[…](inflect: true)` constructs intact.
3. Do NOT translate: brand/product names (Aagedal Photo Agent, Photo Mechanic,
   Lightroom, Camera Raw, Adobe, Apple, Finder, iCloud, Photos, Bridge, ChatGPT, Whisper,
   FFmpeg, SAM, AuraFace, MCP, C2PA), format/standard acronyms (IPTC, XMP, EXIF, JPEG,
   HEIC, RAW, DNG, TIFF, PNG, PDF, CSV, JSON, FTP, SFTP, GPS, LUT, HDR, SDR, ICC, sRGB,
   P3, URL, ID), template tokens in braces like `{city}` `{filename}`, file extensions,
   code/keys in backticks.
4. Keep it concise — UI space is tight. Buttons are short imperatives. Match the
   source's capitalisation style per language convention (German nouns capitalised;
   French/Spanish/Norwegian use sentence case even when English uses Title Case).
5. Norwegian: Bokmål, modern, "du"-form not needed mostly (imperatives). Use
   "bilde/bilder" for photo(s). German: use "du"? NO — use neutral/impersonal or
   "Sie"-free imperatives as Apple does (e.g. "Ordner auswählen"); where address is
   unavoidable use "du" (Apple's current German style). French: vouvoiement where
   address is needed. Spanish: tú-form (Apple style). Chinese: Simplified, Apple
   mainland style, full-width punctuation in Chinese text (，。：？！（）) but keep
   ASCII around format specifiers/acronyms; no spaces between Chinese characters,
   one space between Chinese and Latin words/numbers is acceptable (Apple style uses
   spaces around Latin terms).
6. Plural-style English pairs exist ("1 photo" / "%lld photos") — translate each
   naturally. For "(s)" style text ("photo(s)"), use the language's neutral form.
7. If a key is not natural-language UI text (e.g. a pure symbol, number format,
   "%@", "—", a code identifier), return it unchanged.
8. Output must be valid JSON.

## Glossary (en → nb | de | fr | es | zh-Hans)
- photo / image → bilde | Foto / Bild | photo / image | foto / imagen | 照片 / 图像
- folder → mappe | Ordner | dossier | carpeta | 文件夹
- browser (the grid view) → bildeleser/bla gjennom | Browser | navigateur | explorador | 浏览器
- thumbnail → miniatyrbilde | Miniatur | vignette | miniatura | 缩略图
- caption / description (IPTC) → bildetekst | Bildunterschrift / Beschreibung | légende | pie de foto / descripción | 说明
- headline → overskrift | Überschrift | titre | titular | 标题
- title → tittel | Titel | titre | título | 标题
- keywords → nøkkelord | Stichwörter | mots-clés | palabras clave | 关键字
- rating / stars → vurdering / stjerner | Bewertung / Sterne | note / étoiles | valoración / estrellas | 星级
- colour label → fargeetikett | Farbmarkierung | libellé de couleur | etiqueta de color | 颜色标签
- metadata → metadata | Metadaten | métadonnées | metadatos | 元数据
- sidecar (XMP) → sidefil (XMP-sidefil) | Filialdatei (XMP-Filialdatei) | fichier annexe (XMP) | archivo sidecar (XMP) | 附属文件 (XMP)
- template (metadata) → mal | Vorlage | modèle | plantilla | 模板
- preset → forhåndsinnstilling | Vorgabe | paramètre prédéfini | ajuste preestablecido | 预设
- develop (edit) → fremkalle / redigering | Entwickeln | développement | revelar | 修改照片 / 编辑
- edit (noun, develop edit) → redigering | Bearbeitung | modification | edición | 编辑
- exposure → eksponering | Belichtung | exposition | exposición | 曝光度
- contrast → kontrast | Kontrast | contraste | contraste | 对比度
- highlights → høylys | Lichter | hautes lumières | iluminaciones | 高光
- shadows → skygger | Tiefen | ombres | sombras | 阴影
- whites / blacks → hvitt / svart | Weiß / Schwarz | blancs / noirs | blancos / negros | 白色色阶 / 黑色色阶
- texture / clarity / dehaze → tekstur / klarhet / fjern dis | Struktur / Klarheit / Dunst entfernen | texture / clarté / correction du voile | textura / claridad / neblina | 纹理 / 清晰度 / 去朦胧
- vibrance / saturation → livfullhet / metning | Dynamik / Sättigung | vibrance / saturation | intensidad / saturación | 自然饱和度 / 饱和度
- white balance / temperature / tint → hvitbalanse / temperatur / fargetone | Weißabgleich / Temperatur / Tönung | balance des blancs / température / teinte | balance de blancos / temperatura / matiz | 白平衡 / 色温 / 色调
- tone curve → tonekurve | Gradationskurve | courbe des tonalités | curva de tonos | 色调曲线
- mask / brush / linear gradient / radial gradient → maske / pensel / lineært gradert filter / radialt filter | Maske / Pinsel / Linearer Verlauf / Radialverlauf | masque / pinceau / dégradé linéaire / dégradé radial | máscara / pincel / degradado lineal / degradado radial | 蒙版 / 画笔 / 线性渐变 / 径向渐变
- crop / straighten / rotate → beskjær / rett opp / roter | Freistellen / Gerade ausrichten / Drehen | recadrer / redresser / faire pivoter | recortar / enderezar / girar | 裁剪 / 拉直 / 旋转
- layer → lag | Ebene | calque | capa | 图层
- watermark → vannmerke | Wasserzeichen | filigrane | marca de agua | 水印
- export / import / ingest → eksporter / importer / importer | exportieren / importieren / importieren | exporter / importer / importer | exportar / importar / importar | 导出 / 导入 / 导入
- deliver / delivery → lever / levering | senden / Übermittlung | livrer / livraison | entregar / entrega | 发送 / 交付
- deadline → deadline/frist | Deadline | échéance | plazo de entrega | 截稿
- upload → last opp | hochladen | téléverser/envoyer | subir | 上传
- face / person shown / known people → ansikt / avbildet person / kjente personer | Gesicht / abgebildete Person / bekannte Personen | visage / personne représentée / personnes connues | cara / persona mostrada / personas conocidas | 面孔 / 图中人物 / 已知人物
- jersey number → draktnummer | Trikotnummer | numéro de maillot | dorsal | 球衣号码
- roster / team → tropp / lag | Kader / Team | effectif / équipe | plantilla / equipo | 名单 / 球队
- reject → forkast | ablehnen / Abgelehnt | rejeter | rechazar | 拒绝
- trash → papirkurv | Papierkorb | corbeille | papelera | 废纸篓
- copyright / creator / credit line → opphavsrett / fotograf / kreditering | Copyright / Urheber / Bildnachweis | copyright / créateur / crédit | copyright / creador / crédito | 版权 / 创作者 / 署名
- city / country / sublocation / state → by / land / sted / fylke/delstat | Stadt / Land / Ort / Bundesland | ville / pays / lieu / région | ciudad / país / ubicación / provincia | 城市 / 国家/地区 / 具体位置 / 省/州
- event → hendelse/arrangement | Ereignis | événement | evento | 事件
- voice memo / transcription → talememo / transkripsjon | Sprachmemo / Transkription | mémo vocal / transcription | nota de voz / transcripción | 语音备忘录 / 转写
- scopes / histogram / waveform → målere / histogram / bølgeform | Messwerte / Histogramm / Wellenform | oscilloscopes / histogramme / forme d'onde | osciloscopios / histograma / forma de onda | 示波器 / 直方图 / 波形
- loupe / full screen → lupe / fullskjerm | Lupe / Vollbild | loupe / plein écran | lupa / pantalla completa | 放大镜 / 全屏
- settings → innstillinger | Einstellungen | réglages | ajustes | 设置
