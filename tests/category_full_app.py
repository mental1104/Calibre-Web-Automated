"""启动隔离的完整 CWA 应用，验收真实账号登录、配置目录与生产模板集成。"""
from __future__ import annotations

import os
import sys
from pathlib import Path


def run() -> None:
    """仅在明确的测试挂载中创建合成账号和配置，再启动真实 Web 应用。"""
    if os.environ.get('CATEGORY_SMOKE_FIXTURE') != '1' or not (
        os.path.samefile('/config','/proof/full-config') and
        os.path.samefile('/calibre-library','/proof/full-library')
    ):
        raise RuntimeError('This check requires isolated fixture mounts')
    database=Path('/config/app.db')
    fresh = not database.exists()
    sys.path.insert(0,'/app/calibre-web-automated')
    from werkzeug.security import generate_password_hash
    from cps import app, ub, config_sql, web_server
    from cps.main import main

    ub.init_db(str(database))
    if fresh:
        config_sql._Base.metadata.create_all(ub.session.get_bind())
        ub.session.add(config_sql._Settings(config_calibre_dir='/calibre-library',config_ratelimiter=False))
        account=ub.session.query(ub.User).filter(ub.User.name=='admin').one()
        account.name='category-smoke-admin'
        account.password=generate_password_hash('fixture-password')
        ub.session.commit()
    else:
        # 只允许重开已知的合成账号库，不能把其他配置库当作测试环境。
        ub.session.query(ub.User).filter(ub.User.name=='category-smoke-admin').one()
    Path('/config/user_profiles.json').write_text('{}')
    # 本夹具只验收栏目；去重初始化提示在现网已确认，这里使用同样的已确认状态。
    Path('/config/cwa_duplicate_index_setup_notice_1').touch()
    app.jinja_env.auto_reload=True
    if os.environ.get('BOOK_MANAGEMENT_FIXTURE') == '1':
        from book_management_fixture import prepare_accounts
        prepare_accounts(ub.session)

    def serve() -> bool:
        """完整应用注册完成后监听隔离端口，供容器外浏览器按正常登录流程验证。"""
        # 正式服务用单 OS 线程的 Gevent；Flask 多线程会错误地并发复用旧版全局 SQL 会话。
        app.run(host='0.0.0.0',port=8080,use_reloader=False,threaded=False)
        return True

    web_server.start=serve
    sys.argv=['cps.py','-p',str(database),'-o','/tmp/category-smoke.log','-m']
    main()


if __name__ == '__main__':
    run()
