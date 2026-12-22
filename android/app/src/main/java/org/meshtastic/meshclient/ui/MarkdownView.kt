package org.meshtastic.meshclient.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.unit.dp

/**
 * Лёгкий рендерер Markdown для справки (без внешних зависимостей).
 *
 * Поддерживает подмножество, которое использует [HelpContent]: заголовки
 * `#`/`##`/`###`, абзацы, маркированные (`- `) и нумерованные (`1. `) списки,
 * цитаты `> `, разделитель `---`, инлайн-разметку **жирный**, *курсив*,
 * `код` и [ссылки](url). Полноценный CommonMark (таблицы, вложенность,
 * кодовые блоки ```) не поддерживается — справка их не использует.
 *
 * Парсит блоки построчно, инлайн-разметку — посимвольным сканером (в
 * справке форматирование не вкладывается, поэтому последовательного
 * сканера достаточно).
 */
private sealed class MdBlock {
    data class Heading(val level: Int, val text: String) : MdBlock()
    data class Paragraph(val text: String) : MdBlock()
    data class BulletList(val items: List<String>) : MdBlock()
    data class NumberedList(val items: List<String>) : MdBlock()
    data class Quote(val text: String) : MdBlock()
    data object Hr : MdBlock()
}

/** Разбор Markdown-документа в блоки. */
private fun parseMarkdownBlocks(md: String): List<MdBlock> {
    val blocks = mutableListOf<MdBlock>()
    val lines = md.lines()
    var i = 0
    fun isBlockStart(t: String) =
        t.isEmpty() || t.startsWith("#") || t.startsWith("- ") || t.startsWith("* ") ||
            t.startsWith("> ") || t == "---" || t.matches(Regex("^\\d+\\.\\s"))
    while (i < lines.size) {
        val trimmed = lines[i].trim()
        when {
            trimmed.isEmpty() -> i++
            trimmed.startsWith("###") -> { blocks.add(MdBlock.Heading(3, trimmed.trimStart('#').trim())); i++ }
            trimmed.startsWith("##") -> { blocks.add(MdBlock.Heading(2, trimmed.trimStart('#').trim())); i++ }
            trimmed.startsWith("#") -> { blocks.add(MdBlock.Heading(1, trimmed.trimStart('#').trim())); i++ }
            trimmed == "---" || trimmed == "***" -> { blocks.add(MdBlock.Hr); i++ }
            trimmed.startsWith("> ") -> {
                val sb = StringBuilder(trimmed.removePrefix("> "))
                i++
                while (i < lines.size && lines[i].trim().startsWith("> ")) {
                    sb.append(' ').append(lines[i].trim().removePrefix("> "))
                    i++
                }
                blocks.add(MdBlock.Quote(sb.toString()))
            }
            trimmed.startsWith("- ") || trimmed.startsWith("* ") -> {
                val items = mutableListOf<String>()
                while (i < lines.size) {
                    val t = lines[i].trim()
                    if (t.startsWith("- ") || t.startsWith("* ")) {
                        items.add(t.drop(2).trim()); i++
                    } else if (t.isEmpty() || isBlockStart(t)) {
                        break
                    } else {
                        if (items.isNotEmpty()) items[items.size - 1] += " " + t
                        i++
                    }
                }
                blocks.add(MdBlock.BulletList(items))
            }
            trimmed.matches(Regex("^\\d+\\.\\s.*")) -> {
                val items = mutableListOf<String>()
                while (i < lines.size) {
                    val t = lines[i].trim()
                    if (t.matches(Regex("^\\d+\\.\\s.*"))) {
                        items.add(t.replace(Regex("^\\d+\\.\\s+"), "")); i++
                    } else if (t.isEmpty() || isBlockStart(t)) {
                        break
                    } else {
                        if (items.isNotEmpty()) items[items.size - 1] += " " + t
                        i++
                    }
                }
                blocks.add(MdBlock.NumberedList(items))
            }
            else -> {
                val sb = StringBuilder(trimmed)
                i++
                while (i < lines.size && !isBlockStart(lines[i].trim())) {
                    sb.append(' ').append(lines[i].trim()); i++
                }
                blocks.add(MdBlock.Paragraph(sb.toString()))
            }
        }
    }
    return blocks
}

/** Инлайн-разметка: **жирный**, *курсив*, `код`, [текст](url). */
private fun markdownInline(text: String, linkColor: androidx.compose.ui.graphics.Color): AnnotatedString =
    buildAnnotatedString {
        var i = 0
        val n = text.length
        fun literal(c: Char) { append(c.toString()); i++ }
        while (i < n) {
            when {
                text.startsWith("**", i) && text.indexOf("**", i + 2) > i -> {
                    val end = text.indexOf("**", i + 2)
                    withStyle(SpanStyle(fontWeight = FontWeight.Bold)) { append(text.substring(i + 2, end)) }
                    i = end + 2
                }
                text[i] == '*' && text.indexOf('*', i + 1) > i -> {
                    val end = text.indexOf('*', i + 1)
                    withStyle(SpanStyle(fontStyle = FontStyle.Italic)) { append(text.substring(i + 1, end)) }
                    i = end + 1
                }
                text[i] == '`' && text.indexOf('`', i + 1) > i -> {
                    val end = text.indexOf('`', i + 1)
                    withStyle(SpanStyle(fontFamily = FontFamily.Monospace)) { append(text.substring(i + 1, end)) }
                    i = end + 1
                }
                text[i] == '[' -> {
                    val cb = text.indexOf(']', i)
                    if (cb > i && cb + 1 < n && text[cb + 1] == '(' && text.indexOf(')', cb + 2) > cb) {
                        val cp = text.indexOf(')', cb + 2)
                        withStyle(SpanStyle(color = linkColor)) { append(text.substring(i + 1, cb)) }
                        i = cp + 1
                    } else literal(text[i])
                }
                else -> literal(text[i])
            }
        }
    }

/**
 * Отрисовка Markdown-документа: заголовки, абзацы, списки, цитаты, разделители.
 * Вертикальный скролл — на усмотрение вызывающей стороны (обёрните в
 * verticalScroll).
 */
@Composable
fun MarkdownView(
    markdown: String,
    modifier: Modifier = Modifier,
) {
    val linkColor = MaterialTheme.colorScheme.primary
    val secondary = MaterialTheme.colorScheme.secondary
    Column(modifier) {
        for (block in parseMarkdownBlocks(markdown)) {
            when (block) {
                is MdBlock.Heading -> Text(
                    markdownInline(block.text, linkColor),
                    style = when (block.level) {
                        1 -> MaterialTheme.typography.headlineSmall
                        2 -> MaterialTheme.typography.titleLarge
                        else -> MaterialTheme.typography.titleMedium
                    },
                    fontWeight = FontWeight.Bold,
                    color = MaterialTheme.colorScheme.onSurface,
                    modifier = Modifier.padding(top = 14.dp, bottom = 6.dp),
                )
                is MdBlock.Paragraph -> Text(
                    markdownInline(block.text, linkColor),
                    style = MaterialTheme.typography.bodyMedium,
                    modifier = Modifier.padding(vertical = 4.dp),
                )
                is MdBlock.BulletList -> Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    block.items.forEach { item ->
                        Row(Modifier.padding(start = 6.dp, top = 2.dp, bottom = 2.dp)) {
                            Text("•", color = secondary, modifier = Modifier.width(18.dp))
                            Text(markdownInline(item, linkColor), style = MaterialTheme.typography.bodyMedium)
                        }
                    }
                }
                is MdBlock.NumberedList -> Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    block.items.forEachIndexed { idx, item ->
                        Row(Modifier.padding(start = 6.dp, top = 2.dp, bottom = 2.dp)) {
                            Text("${idx + 1}.", color = secondary, modifier = Modifier.width(22.dp))
                            Text(markdownInline(item, linkColor), style = MaterialTheme.typography.bodyMedium)
                        }
                    }
                }
                is MdBlock.Quote -> Text(
                    markdownInline(block.text, linkColor),
                    style = MaterialTheme.typography.bodyMedium,
                    color = secondary,
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(vertical = 4.dp, horizontal = 8.dp),
                )
                MdBlock.Hr -> HorizontalDivider(Modifier.padding(vertical = 10.dp))
            }
        }
        Spacer(Modifier.height(8.dp))
    }
}