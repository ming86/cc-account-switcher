# Claude Code Multi-Account Switcher

Инструмент для управления несколькими аккаунтами Claude Code на Windows.

✅ **Протестировано и работает на Windows 10/11**

## Версии

- **`ccswitch.sh`** - Bash версия (Linux, macOS, WSL)
- **`ccswitch.ps1`** - PowerShell версия (Windows) ✨
- **`install-alias.ps1`** - Автоустановщик алиаса 'ccs' для Windows

## Требования (Windows PowerShell)

- **PowerShell 5.1+** (встроен в Windows 10/11)
- Права на запись в `%USERPROFILE%\.claude-switch-backup`

## Установка

### Windows PowerShell

1. Откройте PowerShell от имени пользователя (НЕ администратор!)
2. Разрешите выполнение скриптов (если нужно):
   ```powershell
   Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser
   ```

3. Перейдите в директорию со скриптом:
   ```powershell
   cd "D:\working\My_projects\Zenzefi Proxy Platform\zenzefi_backend\scripts"
   ```

## Использование

### Основные команды

```powershell
# Показать справку
.\ccswitch.ps1 -Command help

# Добавить текущий аккаунт
.\ccswitch.ps1 -Command add-account

# Список аккаунтов
.\ccswitch.ps1 -Command list

# Переключиться на следующий аккаунт
.\ccswitch.ps1 -Command switch

# Переключиться на конкретный аккаунт (по номеру)
.\ccswitch.ps1 -Command switch-to -Identifier 2

# Переключиться на конкретный аккаунт (по email)
.\ccswitch.ps1 -Command switch-to -Identifier "user@example.com"

# Удалить аккаунт
.\ccswitch.ps1 -Command remove-account -Identifier "user@example.com"

# Исправить поврежденный конфиг (удалить UTF-8 BOM)
.\ccswitch.ps1 -Command repair-config
```

## Рабочий процесс

### Первая настройка

1. **Войдите в первый аккаунт** через Claude Code
2. **Добавьте его:**
   ```powershell
   .\ccswitch.ps1 -Command add-account
   # Added Account 1: user1@example.com
   ```

3. **Выйдите из Claude Code** и войдите во второй аккаунт
4. **Добавьте второй:**
   ```powershell
   .\ccswitch.ps1 -Command add-account
   # Added Account 2: user2@example.com
   ```

5. **Проверьте список:**
   ```powershell
   .\ccswitch.ps1 -Command list
   # Accounts:
   #   1: user1@example.com
   #   2: user2@example.com (active)
   ```

### Переключение аккаунтов

```powershell
# Переключиться на следующий
.\ccswitch.ps1 -Command switch

# Или на конкретный
.\ccswitch.ps1 -Command switch-to -Identifier 1

# ВАЖНО: Перезапустите Claude Code после переключения!
```

## Хранение данных

### Windows PowerShell

- **Конфигурация аккаунтов:** `%USERPROFILE%\.claude-switch-backup\`
  - `sequence.json` - список аккаунтов
  - `configs\` - backup конфигураций `.claude.json`
  - `credentials\` - backup credentials (зашифрованы)

- **Windows Credential Manager:** `ClaudeCode-Account-{num}-{email}`
  - Резервное хранение в `credentials\` (файлы JSON)

## Безопасность

✅ **Безопасно:**
- Credentials хранятся в Windows Credential Manager
- Резервные файлы в `%USERPROFILE%\.claude-switch-backup\credentials\`
- Только текущий пользователь имеет доступ

⚠️ **Важно:**
- НЕ запускайте скрипт от имени администратора
- НЕ делитесь файлами из `.claude-switch-backup`
- Backup директория автоматически создается при первом запуске

## Устранение проблем

### PowerShell: "Невозможно загрузить файл... запрещено"

```powershell
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser
```

### "Claude Code is running. Please close it first."

Закройте все окна Claude Code и подождите 2-3 секунды.

### "Error: No active Claude account found"

Войдите в Claude Code через UI перед добавлением аккаунта.

### "Claude configuration file is corrupted: Unexpected token '﻿'"

**Проблема:** Файл конфигурации содержит UTF-8 BOM (Byte Order Mark), что делает JSON невалидным.

**Решение 1 (рекомендуется):** Используйте встроенную команду repair-config:
```powershell
.\ccswitch.ps1 -Command repair-config
```

**Решение 2:** Восстановите из backup:
```powershell
$backupFile = "$env:USERPROFILE\.claude.json.backup"
$configFile = "$env:USERPROFILE\.claude\.claude.json"
Copy-Item $backupFile $configFile -Force
```

**Решение 3:** Если проблема повторяется, удалите backup и переинициализируйте:
```powershell
Remove-Item "$env:USERPROFILE\.claude-switch-backup" -Recurse -Force
.\ccswitch.ps1 -Command add-account
```

**Примечание:** Начиная с версии скрипта от 05.12.2025, проблема с BOM исправлена. Все файлы теперь записываются в UTF-8 без BOM.

### "Error: Invalid JSON in..."

Файл конфигурации поврежден:
```powershell
# Попробуйте восстановить
.\ccswitch.ps1 -Command repair-config

# Если не помогло, удалите поврежденный backup и добавьте заново
Remove-Item "$env:USERPROFILE\.claude-switch-backup" -Recurse -Force
.\ccswitch.ps1 -Command add-account
```

## Примеры использования

### Сценарий 1: Работа с двумя аккаунтами

```powershell
# Утро: рабочий аккаунт
.\ccswitch.ps1 -Command switch-to -Identifier work@company.com
# Restart Claude Code

# Вечер: личный аккаунт
.\ccswitch.ps1 -Command switch-to -Identifier personal@gmail.com
# Restart Claude Code
```

### Сценарий 2: Ротация через несколько аккаунтов

```powershell
# Быстрое переключение по кругу
.\ccswitch.ps1 -Command switch  # 1 → 2
.\ccswitch.ps1 -Command switch  # 2 → 3
.\ccswitch.ps1 -Command switch  # 3 → 1
```

### Сценарий 3: Удаление старого аккаунта

```powershell
# Список
.\ccswitch.ps1 -Command list
#   1: old@example.com
#   2: new@example.com (active)

# Удаление
.\ccswitch.ps1 -Command remove-account -Identifier 1
# Are you sure? [y/N] y
# Account-1 (old@example.com) has been removed
```

## Архитектура

### Файлы конфигурации Claude Code

- **Windows:** `%USERPROFILE%\.claude\.claude.json` (primary) или `%USERPROFILE%\.claude.json` (fallback)
- **Credentials:** `%USERPROFILE%\.claude\.credentials.json`

### Формат sequence.json

```json
{
  "activeAccountNumber": 2,
  "lastUpdated": "2025-12-05T10:30:00Z",
  "sequence": [1, 2, 3],
  "accounts": {
    "1": {
      "email": "user1@example.com",
      "uuid": "abc-123",
      "added": "2025-12-01T09:00:00Z"
    },
    "2": {
      "email": "user2@example.com",
      "uuid": "def-456",
      "added": "2025-12-02T14:30:00Z"
    }
  }
}
```

## Совместимость

| Версия | ОС | Хранилище |
|--------|-------|-----------|
| `ccswitch.sh` | Linux, macOS, WSL | Keychain (macOS), файлы (Linux/WSL) |
| `ccswitch.ps1` | Windows 10/11 | Credential Manager + файлы |

## Ограничения

- **PowerShell версия:**
  - Не поддерживает macOS Keychain (только Windows Credential Manager)
  - Требует PowerShell 5.1+ (встроен в Windows 10+)

- **Общие:**
  - Требуется ручной перезапуск Claude Code после переключения
  - Один активный аккаунт в текущей сессии

## Дополнительно

### Установка алиаса 'ccs'

**Автоматическая установка (рекомендуется):**

```powershell
# Запустите установщик
.\install-alias.ps1

# Алиас будет автоматически добавлен в ваш PowerShell Profile
# с поддержкой автодополнения команд!
```

**Ручная установка:**

Добавьте в `$PROFILE` (PowerShell):

```powershell
# Откройте profile
notepad $PROFILE

# Добавьте функцию:
function ccs {
    param($cmd, $id)
    $scriptPath = "D:\working\My_projects\Zenzefi Proxy Platform\zenzefi_backend\scripts\ccswitch.ps1"
    if ($id) {
        & $scriptPath -Command $cmd -Identifier $id
    } else {
        & $scriptPath -Command $cmd
    }
}

# Перезагрузите профиль:
. $PROFILE

# Использование:
# ccs list
# ccs switch
# ccs switch-to 2
```

**Преимущества алиаса:**
- ✅ Короткие команды: `ccs list` вместо `.\ccswitch.ps1 -Command list`
- ✅ Автодополнение команд (Tab completion)
- ✅ Работает из любой директории
- ✅ Автоматическое обновление через `install-alias.ps1`

### Backup и восстановление

```powershell
# Backup всех аккаунтов
$backupDate = Get-Date -Format "yyyy-MM-dd"
Copy-Item "$env:USERPROFILE\.claude-switch-backup" `
          "D:\Backups\claude-switch-$backupDate" -Recurse

# Восстановление
Copy-Item "D:\Backups\claude-switch-2025-12-05" `
          "$env:USERPROFILE\.claude-switch-backup" -Recurse -Force
```

## Лицензия

MIT License - используйте свободно для личных/коммерческих проектов.

## Поддержка

Проблемы? Создайте issue на GitHub или напишите в Telegram: @your_username
