import os from 'node:os'
import path from 'node:path'

export const HOME = os.homedir()
/** 所有数据都在这里：密钥、配对设备、上传的图片与文件、已读位置。卸载时整个删除 */
export const DATA_DIR = process.env.TETHER_HOME || path.join(HOME, '.tether')
export const API_SOCK = path.join(DATA_DIR, 'api.sock')
export const IDENTITY_FILE = path.join(DATA_DIR, 'identity.json')
export const DEVICES_FILE = path.join(DATA_DIR, 'devices.json')
export const CONFIG_FILE = path.join(DATA_DIR, 'config.json')
export const TMUX_CONF = path.join(DATA_DIR, 'tmux.conf')
export const LOG_FILE = path.join(DATA_DIR, 'agent.log')
export const VERSION = '1.1.2'
