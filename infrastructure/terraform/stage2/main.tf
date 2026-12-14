locals {
  app_service_name         = data.terraform_remote_state.stage1.outputs.app_service_name
  app_service_principal_id = data.terraform_remote_state.stage1.outputs.app_service_principal_id
}

resource "mssql_script" "saveapi_user" {
  database_name = data.terraform_remote_state.stage1.outputs.sql_database_name

  create_script = <<-SQL
    IF USER_ID(N'${local.app_service_name}') IS NULL
    BEGIN
      CREATE USER [${local.app_service_name}]
        FROM EXTERNAL PROVIDER
        WITH OBJECT_ID = '${local.app_service_principal_id}';
    END;

    IF NOT EXISTS (
      SELECT 1
      FROM sys.database_role_members drm
      JOIN sys.database_principals role_principal
        ON role_principal.principal_id = drm.role_principal_id
      WHERE role_principal.name = N'db_datareader'
        AND drm.member_principal_id = USER_ID(N'${local.app_service_name}')
    )
      ALTER ROLE db_datareader ADD MEMBER [${local.app_service_name}];

    IF NOT EXISTS (
      SELECT 1
      FROM sys.database_role_members drm
      JOIN sys.database_principals role_principal
        ON role_principal.principal_id = drm.role_principal_id
      WHERE role_principal.name = N'db_datawriter'
        AND drm.member_principal_id = USER_ID(N'${local.app_service_name}')
    )
      ALTER ROLE db_datawriter ADD MEMBER [${local.app_service_name}];

    IF NOT EXISTS (
      SELECT 1
      FROM sys.database_role_members drm
      JOIN sys.database_principals role_principal
        ON role_principal.principal_id = drm.role_principal_id
      WHERE role_principal.name = N'db_ddladmin'
        AND drm.member_principal_id = USER_ID(N'${local.app_service_name}')
    )
      ALTER ROLE db_ddladmin ADD MEMBER [${local.app_service_name}];
  SQL

  read_script = <<-SQL
    SELECT
      dp.name AS user_name,
      dp.type_desc,
      dp.authentication_type_desc,
      CONVERT(nvarchar(36), CONVERT(uniqueidentifier, dp.sid)) AS object_id
    FROM sys.database_principals dp
    WHERE dp.name = N'${local.app_service_name}';
  SQL

  delete_script = <<-SQL
    IF USER_ID(N'${local.app_service_name}') IS NOT NULL
      DROP USER [${local.app_service_name}];
  SQL
}
